# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Run the environment retirement against stand-ins for kubectl and the AWS CLI."""

import contextlib
import copy
import hashlib
import io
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

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools"))
import retire_aws_environment as retire  # noqa: E402

VERIFIED_IDENTITY = retire.identity

IDENTITY = {"environment": "staging", "account": "111122223333", "endpoint": "https://EXAMPLE.gr7.us-west-2.eks.amazonaws.com",
            "region": "us-west-2", "artifact_bucket": "trove-staging-artifacts-abc123"}
DEV = IDENTITY | {"environment": "dev", "artifact_bucket": "trove-dev-artifacts-abc123"}


def item(kind, name, uid, owner=None, **fields):
    metadata = {"name": name, "uid": uid, **({"ownerReferences": [{"uid": owner, "controller": True}]} if owner else {})}
    return {"kind": kind, "metadata": metadata, **fields}


def claim(name, uid, owner, volume):
    return item("PersistentVolumeClaim", name, uid, owner, spec={"volumeName": volume})


def outside_request():
    """A pending claim in another namespace that asks for the earlier volume pv-trove by its name."""
    value = claim("recovery", "claim-recovery", None, "pv-trove")
    value["metadata"]["namespace"] = "restore"
    return value


def volume(name, uid, claim_name, claim_uid, handle, policy="Retain"):
    return item("PersistentVolume", name, uid, spec={
        "claimRef": {"namespace": "trove", "name": claim_name, "uid": claim_uid},
        "persistentVolumeReclaimPolicy": policy, "csi": {"driver": "ebs.csi.aws.com", "volumeHandle": handle}})


class FakeCommands:
    """kubectl and aws over one state. Every call is logged; fail makes matching calls fail; after changes the state."""

    def __init__(self):
        self.objects = {
            "certificates": {"trove-main-tls-cert": item("Certificate", "trove-main-tls-cert", "certificate-1")},
            "services": {"traefik": item("Service", "traefik", "service-1")},
            "clusters": {"trove-db": item("Cluster", "trove-db", "cluster-trove"),
                         "keycloak-db": item("Cluster", "keycloak-db", "cluster-keycloak")},
            "deployments": {"trove-server": item("Deployment", "trove-server", "deployment-1")},
            "replicasets": {"trove-server-5d8": item("ReplicaSet", "trove-server-5d8", "replicaset-1", "deployment-1")},
            "statefulsets": {}, "daemonsets": {},
            "cronjobs": {"trove-artifact-backup": item("CronJob", "trove-artifact-backup", "cronjob-1")},
            "jobs": {"trove-artifact-backup-29": item("Job", "trove-artifact-backup-29", "job-1", "cronjob-1"),
                     "trove-db-1-initdb": item("Job", "trove-db-1-initdb", "job-2", "cluster-trove")},
            "persistentvolumeclaims": {"trove-db-1": claim("trove-db-1", "claim-trove", "cluster-trove", "pv-trove"),
                                       "keycloak-db-1": claim("keycloak-db-1", "claim-keycloak", "cluster-keycloak", "pv-keycloak")},
            "persistentvolumes": {"pv-trove": volume("pv-trove", "pv-1", "trove-db-1", "claim-trove", "vol-0a1"),
                                  "pv-keycloak": volume("pv-keycloak", "pv-2", "keycloak-db-1", "claim-keycloak", "vol-0b2"),
                                  "pv-other": item("PersistentVolume", "pv-other", "pv-3", spec={
                                      "claimRef": {"namespace": "kube-system", "name": "other", "uid": "x"}})},
        }
        # EBS volumes with the states that describe-volumes returns one after the other; the last one stays.
        # MISSING leaves the field out, None reports it as null.
        self.ebs = {"vol-0a1": {"claim": "trove-db-1", "states": ["in-use"]},
                    "vol-0b2": {"claim": "keycloak-db-1", "states": ["in-use"]}}
        self.buckets = {IDENTITY["artifact_bucket"]: {"studies/s1/artifacts/a1.json", "studies/s2/artifacts/a2.bin"},
                        "trove-staging-backups-abc123": {"artifacts/studies/s1/artifacts/a1.json"}}
        # Each command with the timeout it ran with.
        self.calls, self.documents, self.removed = [], [], []
        self.fail = None
        self.after, self.before = {}, {}
        self.stuck = set()
        self.hang = None
        # A controlled clock that each deletion advances by cost seconds, when a test sets it.
        self.clock, self.cost = None, 0
        self.started = time.monotonic()

    @property
    def log(self):
        return [command for command, _ in self.calls]

    def __call__(self, command, input=None, capture_output=True, text=True, timeout=None):
        self.calls.append((command, timeout))
        if time.monotonic() - self.started > 30:
            raise AssertionError("The command does not end.")
        line = " ".join(command)
        if self.hang and self.hang in line:
            # A stalled command ends only at its timeout.
            if timeout is None:
                raise AssertionError(f"A stalled command without a timeout never ends: {command}")
            raise subprocess.TimeoutExpired(command, timeout)
        if self.fail and self.fail in line:
            return subprocess.CompletedProcess(command, 1, "", "Error from server (InternalError): connection reset")
        for pattern, change in list(self.before.items()):
            if pattern in line:
                del self.before[pattern]
                change(self)
        if self.clock and (command[1:3] == ["delete", "--raw"] or command[1:3] == ["ec2", "delete-volume"]):
            self.clock.now += self.cost
        try:
            result = subprocess.CompletedProcess(command, 0, self.kubectl(command[1:], input) if command[0] == "kubectl"
                                                 else self.aws(command[1:]), "")
        except LookupError as error:
            result = subprocess.CompletedProcess(command, 1, "", str(error))
        for pattern, change in list(self.after.items()):
            if pattern in line:
                del self.after[pattern]
                change(self)
        return result

    def kubectl(self, arguments, document):
        self.assert_request_timeout(arguments)
        if arguments[0] == "get" and "--ignore-not-found" in arguments:
            found = self.objects[arguments[1].partition(".")[0]].get(arguments[2])
            return json.dumps(found) if found else ""
        if arguments[0] == "get":
            # Volumes have no namespace. A listing of namespaced objects without --namespace or --all-namespaces reads the
            # namespace default, which holds nothing here.
            kinds = [kind.partition(".")[0] for kind in arguments[1].split(",")]
            namespace = arguments[arguments.index("--namespace") + 1] if "--namespace" in arguments else "default"
            return json.dumps({"items": [self.listed(kind, value) for kind in kinds for value in self.objects[kind].values()
                                         if kind == "persistentvolumes" or "--all-namespaces" in arguments or
                                         value["metadata"].get("namespace", "trove") == namespace]})
        assert arguments[:2] == ["delete", "--raw"] and arguments[3:5] == ["--filename", "-"], arguments
        document = json.loads(document)
        self.documents.append(document)
        *_, kind, name = arguments[2].split("/")
        found = self.objects[kind].get(name)
        if found is None:
            raise LookupError(f"Error from server (NotFound): {kind} {name} not found")
        if found["metadata"]["uid"] != document["preconditions"]["uid"]:
            raise LookupError("Error from server (Conflict): the UID in the precondition does not match")
        if name not in self.stuck:
            self.remove(kind, name)
            self.removed.append(arguments[2])
        return ""

    @staticmethod
    def listed(kind, value):
        """An object as Kubernetes lists it. Objects in trove leave out their namespace in the state."""
        value = copy.deepcopy(value)
        if kind != "persistentvolumes":
            value["metadata"].setdefault("namespace", "trove")
        return value

    def remove(self, kind, name):
        """Delete an object, its dependents first, and release the EBS volume of a claim."""
        removed = self.objects[kind].pop(name)["metadata"]["uid"]
        for other_kind, values in self.objects.items():
            for other in list(values):
                if retire.controller(values[other]) == removed:
                    self.remove(other_kind, other)
        if kind == "persistentvolumeclaims":
            for value in self.objects["persistentvolumes"].values():
                if value["spec"]["claimRef"]["name"] == name:
                    self.ebs[value["spec"]["csi"]["volumeHandle"]]["states"] = ["available"]

    @staticmethod
    def assert_request_timeout(arguments):
        if arguments[-1] != f"--request-timeout={retire.REQUEST_SECONDS}s":
            raise AssertionError(f"kubectl without a request timeout: {arguments}")

    def aws(self, arguments):
        if arguments[-6:] != ["--cli-connect-timeout", "10", "--cli-read-timeout", str(retire.REQUEST_SECONDS), "--output", "json"]:
            raise AssertionError(f"aws without a request timeout: {arguments}")
        if arguments[:2] == ["ec2", "describe-volumes"]:
            handle = arguments[3]
            if handle not in self.ebs:
                raise LookupError("An error occurred (InvalidVolume.NotFound) when calling the DescribeVolumes operation")
            volume = self.ebs[handle]
            state = volume["states"].pop(0) if len(volume["states"]) > 1 else volume["states"][0]
            return json.dumps({"Volumes": [{"VolumeId": handle, **({} if state == "MISSING" else {"State": state}), "Tags": [
                {"Key": "kubernetes.io/created-for/pvc/name", "Value": volume["claim"]},
                {"Key": "kubernetes.io/created-for/pvc/namespace", "Value": "trove"}]}]})
        if arguments[:2] == ["ec2", "delete-volume"]:
            del self.ebs[arguments[3]]
            self.removed.append(" ".join(arguments[:4]))
            return "{}"
        if arguments[:2] == ["s3", "rm"]:
            # Without --recursive, or with --dryrun, the command removes no object of these keys.
            self.removed.append(" ".join(arguments[:3]))
            options = arguments[3:-6]
            if set(options) - {"--recursive", "--only-show-errors", "--dryrun"}:
                raise AssertionError(f"Unexpected removal options: {options}")
            if "--recursive" in options and "--dryrun" not in options:
                self.buckets[arguments[2].removeprefix("s3://")].clear()
            return ""
        raise AssertionError(f"Unexpected aws call: {arguments}")

    def deletions(self):
        """The deletions that were requested, also of objects that were already gone."""
        return [command[3] if command[0] == "kubectl" else " ".join(command[1:5] if command[2] == "delete-volume" else command[1:4])
                for command in self.log if command[1:3] in (["delete", "--raw"], ["ec2", "delete-volume"], ["s3", "rm"])]


FULL = [
    "/apis/cert-manager.io/v1/namespaces/trove/certificates/trove-main-tls-cert",
    "/api/v1/namespaces/trove/services/traefik",
    "/apis/batch/v1/namespaces/trove/cronjobs/trove-artifact-backup",
    "/apis/apps/v1/namespaces/trove/deployments/trove-server",
    "/apis/postgresql.cnpg.io/v1/namespaces/trove/clusters/keycloak-db",
    "/apis/postgresql.cnpg.io/v1/namespaces/trove/clusters/trove-db",
    "/api/v1/namespaces/trove/persistentvolumeclaims/keycloak-db-1",
    "/api/v1/namespaces/trove/persistentvolumeclaims/trove-db-1",
    "ec2 delete-volume --volume-id vol-0a1",
    "ec2 delete-volume --volume-id vol-0b2",
    "s3 rm s3://trove-staging-artifacts-abc123"]


class RetirementTests(unittest.TestCase):
    def setUp(self):
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.fake = FakeCommands()
        self.identity, self.policy = dict(IDENTITY), None
        self.enterContext(patch.object(retire.subprocess, "run", self.fake))
        # The tool's own verification runs over stand-ins for the cluster and the applied state that describe self.identity.
        self.enterContext(patch.object(retire.reset, "require_cluster", lambda environment: (
            self.identity["account"], self.identity["endpoint"], "operator")))
        self.enterContext(patch.object(retire.reset, "applied_state", lambda account, environment: ({
            "cluster_name": f"trove-{self.identity['environment']}", "cluster_endpoint": self.identity["endpoint"],
            "artifact_bucket": self.identity["artifact_bucket"], "runtime_access_fenced": True, "recovery_policy": self.policy},
            {"region": self.identity["region"]})))
        self.assertIs(retire.identity, VERIFIED_IDENTITY)
        self.enterContext(patch.object(retire, "POLL_SECONDS", 0))

    def run_tool(self, *arguments, environment="staging"):
        output, errors = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
            code = retire.main(["--environment", environment, *arguments])
        return code, output.getvalue(), errors.getvalue()

    def inventory(self):
        record = self.directory / f"record-{len(list(self.directory.iterdir()))}.json"
        code, output, errors = self.run_tool("inventory", "--record", str(record))
        self.assertEqual(code, 0, errors)
        self.assertIn(hashlib.sha256(record.read_bytes()).hexdigest(), output)
        return record

    def delete(self, record, *options, environment="staging", **changes):
        """Run delete with the approved record after the inventory, with the fake prepared by changes."""
        self.fake.calls.clear()
        for name, value in changes.items():
            setattr(self.fake, name, value)
        return self.run_tool(*options, "delete", "--record", str(record), "--sha256", hashlib.sha256(record.read_bytes()).hexdigest(),
                             environment=environment)

    def test_inventory_records_identities_and_changes_nothing(self):
        record = json.loads(self.inventory().read_text())
        self.assertEqual(self.fake.deletions(), [])
        self.assertEqual(record, {"format": 2} | IDENTITY | {
            "certificate": {"name": "trove-main-tls-cert", "uid": "certificate-1"}, "service": "service-1",
            "clusters": {"keycloak-db": "cluster-keycloak", "trove-db": "cluster-trove"},
            # The ReplicaSet and the Jobs go with the recorded objects that control them.
            "workloads": {"cronjobs.batch/trove-artifact-backup": "cronjob-1", "deployments.apps/trove-server": "deployment-1"},
            "claims": {"keycloak-db-1": {"uid": "claim-keycloak", "owner": "cluster-keycloak", "volume": "pv-keycloak"},
                       "trove-db-1": {"uid": "claim-trove", "owner": "cluster-trove", "volume": "pv-trove"}},
            "volumes": {"pv-keycloak": {"uid": "pv-2", "namespace": "trove", "claim": "keycloak-db-1", "claim_uid": "claim-keycloak",
                                        "policy": "Retain", "driver": "ebs.csi.aws.com", "handle": "vol-0b2"},
                        "pv-trove": {"uid": "pv-1", "namespace": "trove", "claim": "trove-db-1", "claim_uid": "claim-trove",
                                     "policy": "Retain", "driver": "ebs.csi.aws.com", "handle": "vol-0a1"}}})
        # The inventory refuses a record that delete would refuse, before it prints a digest.
        size = len(self.directory.joinpath("record-0.json").read_bytes())
        for limit, accepted in ((size, True), (size - 1, False)):
            with self.subTest(limit=limit), patch.object(retire, "RECORD_BYTES", limit):
                path = self.directory / f"limit-{limit}.json"
                code, output, errors = self.run_tool("inventory", "--record", str(path))
                self.assertEqual((code, path.exists(), "SHA-256" in output), (0, True, True) if accepted else (1, False, False))
                if not accepted:
                    self.assertIn(f"would be larger than {limit} bytes", errors)
        # A record without the format 2, or with another one, is refused before any deletion.
        for name, value in (("earlier", None), ("later", 3)):
            with self.subTest(format=value):
                other = self.directory / f"{name}.json"
                other.write_text(json.dumps({key: item for key, item in (record | {"format": value}).items() if item is not None}))
                code, _, errors = self.delete(other)
                self.assertEqual(code, 1)
                self.assertIn(f"has the format {value}, and this version reads only the format 2", errors)
                self.assertEqual(self.fake.deletions(), [])
        # An existing record is never overwritten.
        path = self.directory / "record-0.json"
        self.assertEqual(self.run_tool("inventory", "--record", str(path))[0], 1)

    def test_inventory_refuses_what_the_retirement_cannot_account_for(self):
        def other_database(fake):
            fake.objects["clusters"]["restore-check"] = item("Cluster", "restore-check", "cluster-3")

        def deleted_by_kubernetes(fake):
            fake.objects["persistentvolumes"]["pv-trove"]["spec"]["persistentVolumeReclaimPolicy"] = "Delete"

        def unbound(fake):
            fake.objects["persistentvolumeclaims"]["trove-db-1"]["spec"]["volumeName"] = None

        def earlier_claim(fake):
            fake.objects["persistentvolumes"]["pv-trove"]["spec"]["claimRef"]["uid"] = "claim-earlier"

        def other_claims_volume(fake):
            fake.ebs["vol-0a1"]["claim"] = "keycloak-db-1"

        def other_driver(fake):
            fake.objects["persistentvolumes"]["pv-trove"]["spec"]["csi"]["driver"] = "efs.csi.aws.com"

        def in_tree(fake):
            spec = fake.objects["persistentvolumes"]["pv-trove"]["spec"]
            spec["awsElasticBlockStore"] = {"volumeID": "aws://us-west-2a/" + spec.pop("csi")["volumeHandle"]}

        for change, message in ((other_database, "other databases than trove-db and keycloak-db: restore-check"),
                                (deleted_by_kubernetes, "pv-trove of trove-db-1 is not retained"),
                                (unbound, "trove-db-1 is not bound"),
                                (earlier_claim, "another incarnation of the claim trove-db-1"),
                                (other_claims_volume, "vol-0a1 was not created for the claim trove/trove-db-1"),
                                (other_driver, "pv-trove is not an EBS volume of ebs.csi.aws.com"),
                                (in_tree, "pv-trove is not an EBS volume of ebs.csi.aws.com")):
            with self.subTest(change=change.__name__):
                self.fake = FakeCommands()
                change(self.fake)
                with patch.object(retire.subprocess, "run", self.fake):
                    code, _, errors = self.run_tool("inventory", "--record", str(self.directory / change.__name__))
                self.assertEqual(code, 1)
                self.assertIn(message, errors)
                self.assertFalse((self.directory / change.__name__).exists())

    def test_a_claim_without_a_volume_is_deleted_by_its_uid(self):
        # A replacement trove-db that never started left a pending claim and no volume. Without a controlling owner it
        # outlives the deletion of the Cluster, so its own deletion is what removes it.
        self.fake.objects["persistentvolumeclaims"]["trove-db-1"] = claim("trove-db-1", "claim-pending", None, None)
        del self.fake.objects["persistentvolumes"]["pv-trove"], self.fake.ebs["vol-0a1"]
        state = copy.deepcopy((self.fake.objects, self.fake.ebs))
        record = self.inventory()
        self.assertEqual(json.loads(record.read_text())["claims"]["trove-db-1"], {"uid": "claim-pending", "owner": None, "volume": None})
        path = "/api/v1/namespaces/trove/persistentvolumeclaims/trove-db-1"

        # A volume that binds the claim after the inventory stops the deletion before anything is deleted.
        def bound(fake):
            fake.objects["persistentvolumeclaims"]["trove-db-1"]["spec"]["volumeName"] = "pv-new"
            fake.objects["persistentvolumes"]["pv-new"] = volume("pv-new", "pv-9", "trove-db-1", "claim-pending", "vol-0c3")

        bound(self.fake)
        code, _, errors = self.delete(record)
        self.assertEqual(code, 1)
        self.assertIn("claim trove-db-1", errors)
        self.assertEqual(self.fake.deletions(), [])

        # A claim that replaces it after the last check and before its deletion request is kept.
        def replaced(fake):
            fake.objects["persistentvolumeclaims"]["trove-db-1"] = claim("trove-db-1", "claim-replacement", None, None)

        self.fake.objects, self.fake.ebs = copy.deepcopy(state)
        self.fake.documents.clear()
        code, _, errors = self.delete(record, before={path: replaced})
        self.assertEqual(code, 1)
        self.assertIn("Conflict", errors)
        self.assertEqual(self.fake.documents[-1]["preconditions"]["uid"], "claim-pending")
        self.assertEqual(self.fake.objects["persistentvolumeclaims"]["trove-db-1"]["metadata"]["uid"], "claim-replacement")

        self.fake.objects, self.fake.ebs = copy.deepcopy(state)
        self.fake.documents.clear()
        code, _, errors = self.delete(record)
        self.assertEqual(code, 0, errors)
        self.assertEqual(self.fake.deletions(), [entry for entry in FULL if entry != "ec2 delete-volume --volume-id vol-0a1"])
        self.assertEqual([document["preconditions"]["uid"] for document in self.fake.documents][-1:], ["claim-pending"])
        self.assertIn(path, self.fake.removed)
        self.assertNotIn("trove-db-1", self.fake.objects["persistentvolumeclaims"])

    def historical(self, current="pending"):
        """Reset the fake to dev after an interrupted restore: the retained volume of the earlier trove-db-1 is released, and
        the current trove-db-1 is pending or bound to a new volume."""
        self.fake.__init__()
        self.identity, self.policy = DEV, retire.DISPOSABLE
        self.fake.buckets[DEV["artifact_bucket"]] = {"studies/s1/artifacts/a1.json"}
        objects = self.fake.objects
        objects["persistentvolumes"]["pv-trove"]["spec"]["claimRef"]["uid"] = "claim-earlier"
        objects["persistentvolumes"]["pv-trove"]["status"] = {"phase": "Released"}
        self.fake.ebs["vol-0a1"]["states"] = ["available"]
        if current == "pending":
            objects["persistentvolumeclaims"]["trove-db-1"] = claim("trove-db-1", "claim-pending", None, None)
        else:
            objects["persistentvolumeclaims"]["trove-db-1"] = claim("trove-db-1", "claim-new", "cluster-trove", "pv-new")
            objects["persistentvolumes"]["pv-new"] = volume("pv-new", "pv-9", "trove-db-1", "claim-new", "vol-0c3")
            self.fake.ebs["vol-0c3"] = {"claim": "trove-db-1", "states": ["in-use"]}

    def released(self):
        record = self.directory / f"released-{len(list(self.directory.iterdir()))}.json"
        code, output, errors = self.run_tool("released", "--record", str(record), environment="dev")
        self.assertEqual(code, 0, errors)
        self.assertIn(hashlib.sha256(record.read_bytes()).hexdigest(), output)
        return record

    def dispose(self, record, **changes):
        self.fake.calls.clear()
        self.fake.documents.clear()
        for name, value in changes.items():
            setattr(self.fake, name, value)
        return self.run_tool("dispose", "--record", str(record), "--sha256", hashlib.sha256(record.read_bytes()).hexdigest(),
                             environment="dev")

    def test_a_released_volume_of_an_earlier_claim_is_disposed_of_by_its_uid(self):
        path, handle = "/api/v1/persistentvolumes/pv-trove", "ec2 delete-volume --volume-id vol-0a1"
        for current in ("pending", "bound"):
            with self.subTest(current=current):
                self.historical(current)
                # The retirement inventory refuses the volume of the earlier claim.
                code, _, errors = self.run_tool("inventory", "--record", str(self.directory / f"refused-{current}"), environment="dev")
                self.assertEqual(code, 1)
                self.assertIn("another incarnation of the claim trove-db-1", errors)
                record = self.released()
                self.assertEqual(self.fake.deletions(), [])
                content = json.loads(record.read_text())
                self.assertEqual(content, {"format": "released-1", **DEV,
                                           "volumes": {"pv-trove": {"uid": "pv-1", "namespace": "trove", "claim": "trove-db-1",
                                                                    "claim_uid": "claim-earlier", "policy": "Retain",
                                                                    "driver": "ebs.csi.aws.com", "handle": "vol-0a1"}}})
                code, _, errors = self.dispose(record)
                self.assertEqual(code, 0, errors)
                self.assertEqual(self.fake.deletions(), [path, handle])
                self.assertEqual([document["preconditions"]["uid"] for document in self.fake.documents], ["pv-1"])
                self.assertNotIn("pv-trove", self.fake.objects["persistentvolumes"])
                self.assertNotIn("vol-0a1", self.fake.ebs)
                # A repeated dispose accepts what is gone, and the retirement removes everything else.
                code, _, errors = self.dispose(record)
                self.assertEqual((code, self.fake.deletions()), (0, []), errors)
                code, _, errors = self.delete(self.inventory_for("dev"), environment="dev")
                self.assertEqual(code, 0, errors)
                volumes = ["vol-0b2"] + (["vol-0c3"] if current == "bound" else [])
                self.assertEqual(self.fake.deletions(), [entry for entry in FULL if entry.startswith("/")] + [
                    f"ec2 delete-volume --volume-id {handle}" for handle in volumes] + ["s3 rm s3://trove-dev-artifacts-abc123"])
                self.assertEqual((self.fake.objects["persistentvolumeclaims"], self.fake.ebs), ({}, {}))

    def test_the_released_record_refuses_what_is_not_safe_to_delete(self):
        def other_environment(test):
            test.identity = dict(IDENTITY)

        def bounded(test):
            test.policy = {"mode": "bounded", "window_days": 30}

        def requested(test):
            # A current claim that asks for the earlier volume, which Kubernetes has not bound yet.
            test.fake.objects["persistentvolumeclaims"]["trove-db-1"]["spec"]["volumeName"] = "pv-trove"

        def requested_elsewhere(test):
            test.fake.objects["persistentvolumeclaims"]["restore/recovery"] = outside_request()

        def restore_check(test):
            # A restore check left its own database, with the released volume of an earlier claim.
            test.fake.objects["clusters"]["trove-db-restore"] = item("Cluster", "trove-db-restore", "cluster-restore")
            test.fake.objects["persistentvolumeclaims"]["trove-db-restore-1"] = claim("trove-db-restore-1", "claim-restore",
                                                                                      "cluster-restore", None)
            test.fake.objects["persistentvolumes"]["pv-restore"] = volume("pv-restore", "pv-5", "trove-db-restore-1",
                                                                          "claim-restore-earlier", "vol-0d4")
            test.fake.objects["persistentvolumes"]["pv-restore"]["status"] = {"phase": "Released"}
            test.fake.ebs["vol-0d4"] = {"claim": "trove-db-restore-1", "states": ["available"]}

        def handle_reused(test):
            test.fake.objects["persistentvolumes"]["pv-copy"] = volume("pv-copy", "pv-8", "copy", "claim-copy", "vol-0a1")
            test.fake.objects["persistentvolumes"]["pv-copy"]["spec"]["claimRef"]["namespace"] = "restore"

        def not_released(test):
            test.fake.objects["persistentvolumes"]["pv-trove"]["status"] = {"phase": "Bound"}

        def not_retained(test):
            test.fake.objects["persistentvolumes"]["pv-trove"]["spec"]["persistentVolumeReclaimPolicy"] = "Delete"

        def no_claim_uid(test):
            test.fake.objects["persistentvolumes"]["pv-trove"]["spec"]["claimRef"]["uid"] = None
            # A volume without a claim UID is no earlier binding, and the retirement inventory refuses it instead.
            test.fake.objects["persistentvolumes"]["pv-trove"]["status"] = {"phase": "Available"}

        def attached(test):
            test.fake.ebs["vol-0a1"]["states"] = ["in-use"]

        def other_claims_volume(test):
            test.fake.ebs["vol-0a1"]["claim"] = "keycloak-db-1"

        for change, message in ((other_environment, "only in dev with the applied disposable recovery policy"),
                                (bounded, "only in dev with the applied disposable recovery policy"),
                                (requested, "The claim trove/trove-db-1 requests the volume pv-trove"),
                                (requested_elsewhere, "The claim restore/recovery requests the volume pv-trove"),
                                (restore_check, "other databases than trove-db and keycloak-db: trove-db-restore"),
                                (handle_reused, "The volume pv-copy also names the EBS volume vol-0a1 of pv-trove"),
                                (not_released, "pv-trove of an earlier claim trove-db-1 is not a released"),
                                (not_retained, "pv-trove of an earlier claim trove-db-1 is not a released"),
                                (attached, "vol-0a1 of pv-trove is in-use"),
                                (other_claims_volume, "vol-0a1 was not created for the claim trove/trove-db-1")):
            with self.subTest(change=change.__name__):
                self.historical()
                change(self)
                path = self.directory / change.__name__
                code, _, errors = self.run_tool("released", "--record", str(path), environment=self.identity["environment"])
                self.assertEqual(code, 1)
                self.assertIn(message, errors)
                self.assertFalse(path.exists())
                self.assertEqual(self.fake.deletions(), [])
        with self.subTest(change="no_claim_uid"):
            self.historical()
            no_claim_uid(self)
            self.assertEqual(json.loads(self.released().read_text())["volumes"], {})

    def test_dispose_deletes_nothing_that_changed_since_the_approval(self):
        path = "/api/v1/persistentvolumes/pv-trove"

        def copy_of_the_handle(fake):
            fake.objects["persistentvolumes"]["pv-copy"] = volume("pv-copy", "pv-8", "copy", "claim-copy", "vol-0a1")
            fake.objects["persistentvolumes"]["pv-copy"]["spec"]["claimRef"]["namespace"] = "restore"

        def bound_again(fake):
            fake.objects["persistentvolumes"]["pv-trove"]["spec"]["claimRef"]["uid"] = "claim-pending"
            fake.objects["persistentvolumes"]["pv-trove"]["status"] = {"phase": "Bound"}

        def replaced(fake):
            fake.objects["persistentvolumes"]["pv-trove"] = copy.deepcopy(fake.objects["persistentvolumes"]["pv-trove"])
            fake.objects["persistentvolumes"]["pv-trove"]["metadata"]["uid"] = "pv-7"

        def attached(fake):
            fake.ebs["vol-0a1"]["states"] = ["in-use"]

        def retagged(fake):
            fake.ebs["vol-0a1"]["claim"] = "keycloak-db-1"

        def requested(fake):
            fake.objects["persistentvolumeclaims"]["trove-db-1"]["spec"]["volumeName"] = "pv-trove"

        def restore_check(fake):
            fake.objects["clusters"]["trove-db-restore"] = item("Cluster", "trove-db-restore", "cluster-restore")

        def requested_elsewhere(fake):
            fake.objects["persistentvolumeclaims"]["restore/recovery"] = outside_request()

        def recreated(fake):
            # Another volume takes the name of the deleted one, with the same EBS volume.
            fake.objects["persistentvolumes"]["pv-trove"] = volume("pv-trove", "pv-7", "copy", "claim-copy", "vol-0a1")
            fake.objects["persistentvolumes"]["pv-trove"]["spec"]["claimRef"]["namespace"] = "restore"

        def attached_after_the_first_check(fake):
            # The first check of all volumes sees it available, the check right before its deletion attached.
            fake.ebs["vol-0a1"]["states"] = ["available", "in-use"]

        before = "get persistentvolumeclaims"
        # Each case: what changes, when, the refusal, and whether the volume object is gone afterwards. What changes before
        # the first deletion stops dispose before it requests any.
        for name, changes, message, gone in (
                ("bound_again", {"before": {before: bound_again}}, "pv-trove changed since the approval", False),
                ("handle_reused", {"before": {before: copy_of_the_handle}}, "pv-copy also names the EBS volume vol-0a1", False),
                ("requested", {"before": {before: requested}}, "The claim trove/trove-db-1 requests the volume pv-trove", False),
                ("requested_elsewhere", {"before": {before: requested_elsewhere}}, "restore/recovery requests the volume", False),
                ("attached_after_the_first_check", {"before": {"get clusters": attached_after_the_first_check}},
                 "vol-0a1 of pv-trove is in-use", False),
                ("restore_check", {"before": {before: restore_check}}, "other databases than trove-db and keycloak-db", False),
                ("attached", {"before": {before: attached}}, "vol-0a1 of pv-trove is in-use", False),
                ("retagged", {"before": {before: retagged}}, "vol-0a1 was not created for the claim trove/trove-db-1", False),
                ("failed_description", {"fail": "describe-volumes"}, "describe-volumes failed", False),
                ("replaced", {"before": {path: replaced}}, "Conflict", False),
                ("failed_volume_deletion", {"fail": path}, "failed", False),
                ("handle_named_after_the_deletion", {"after": {path: copy_of_the_handle}}, "pv-copy also names the EBS volume", True),
                ("requested_after_the_deletion", {"after": {path: requested}}, "trove-db-1 requests the volume pv-trove", True),
                ("requested_elsewhere_after_the_deletion", {"after": {path: requested_elsewhere}},
                 "restore/recovery requests the volume pv-trove", True),
                ("recreated_after_the_deletion", {"after": {path: recreated}},
                 "The volume pv-trove also names the EBS volume vol-0a1 of pv-trove", False),
                ("attached_after_the_deletion", {"after": {path: attached}}, "is in-use. Run dispose again", True),
                ("failed_ebs_deletion", {"fail": "delete-volume"}, "failed", True)):
            with self.subTest(change=name):
                self.historical()
                record = self.released()
                code, _, errors = self.dispose(record, **changes)
                self.assertEqual(code, 1)
                self.assertIn(message, errors)
                self.assertIn("vol-0a1", self.fake.ebs)
                self.assertNotIn("ec2 delete-volume --volume-id vol-0a1", self.fake.removed)
                self.assertEqual("pv-trove" not in self.fake.objects["persistentvolumes"], gone)
                if name not in ("replaced", "failed_volume_deletion", "recreated_after_the_deletion") and not gone:
                    self.assertEqual(self.fake.deletions(), [])
                if name == "recreated_after_the_deletion":
                    self.assertEqual(self.fake.deletions(), [path])
                    self.assertEqual(self.fake.objects["persistentvolumes"]["pv-trove"]["metadata"]["uid"], "pv-7")
                if name == "replaced":
                    self.assertEqual(self.fake.documents[-1]["preconditions"]["uid"], "pv-1")
                    self.assertEqual(self.fake.objects["persistentvolumes"]["pv-trove"]["metadata"]["uid"], "pv-7")
                if name == "requested_after_the_deletion":
                    # A retry after the volume object is gone checks the claims again before the EBS volume.
                    code, _, errors = self.dispose(record)
                    self.assertEqual(code, 1)
                    self.assertIn("trove-db-1 requests the volume pv-trove", errors)
                    self.assertEqual(self.fake.deletions(), [])
                if name == "failed_ebs_deletion":
                    # An interruption between both deletions is finished by dispose with the same record.
                    code, _, errors = self.dispose(record, fail=None)
                    self.assertEqual(code, 0, errors)
                    self.assertEqual(self.fake.deletions(), ["ec2 delete-volume --volume-id vol-0a1"])
                    self.assertNotIn("vol-0a1", self.fake.ebs)
        # With two approved volumes, the second one that is no longer safe to delete also keeps the first.
        first = "ec2 delete-volume --volume-id vol-0b2"
        for attached_second, changes in ((True, {"before": {before: attached}}), (False, {}),
                                         (True, {"after": {first: attached}}), (True, {"after": {first: retagged}})):
            with self.subTest(volumes=2, changes=changes):
                self.historical()
                objects = self.fake.objects
                objects["persistentvolumeclaims"]["keycloak-db-1"] = claim("keycloak-db-1", "claim-keycloak-new", "cluster-keycloak", None)
                objects["persistentvolumes"]["pv-keycloak"]["status"] = {"phase": "Released"}
                self.fake.ebs["vol-0b2"]["states"] = ["available"]
                record = self.released()
                self.assertEqual(sorted(json.loads(record.read_text())["volumes"]), ["pv-keycloak", "pv-trove"])
                code, _, errors = self.dispose(record, **changes)
                if "after" in changes:
                    # The second volume changed after the first one was deleted, and it survives.
                    self.assertEqual((code, self.fake.deletions()), (1, ["/api/v1/persistentvolumes/pv-keycloak", first]))
                    self.assertIn("vol-0a1", errors)
                    self.assertIn("pv-trove", self.fake.objects["persistentvolumes"])
                    self.assertIn("vol-0a1", self.fake.ebs)
                elif attached_second:
                    self.assertEqual((code, self.fake.deletions()), (1, []))
                    self.assertIn("vol-0a1 of pv-trove is in-use", errors)
                else:
                    self.assertEqual(code, 0, errors)
                    self.assertEqual(self.fake.deletions(), [
                        "/api/v1/persistentvolumes/pv-keycloak", "ec2 delete-volume --volume-id vol-0b2",
                        "/api/v1/persistentvolumes/pv-trove", "ec2 delete-volume --volume-id vol-0a1"])
        # Each step reads only its own records.
        self.historical()
        released = self.released()
        code, _, errors = self.run_tool("delete", "--record", str(released), "--sha256",
                                        hashlib.sha256(released.read_bytes()).hexdigest(), environment="dev")
        self.assertIn("has the format released-1", errors)
        self.assertEqual(self.fake.deletions(), [])
        self.fake.__init__()
        retirement = self.inventory_for("dev")
        code, _, errors = self.dispose(retirement)
        self.assertIn("has the format 2, and this version reads only the format released-1", errors)
        self.assertEqual(self.fake.deletions(), [])

    def inventory_for(self, environment):
        record = self.directory / f"record-{len(list(self.directory.iterdir()))}.json"
        code, _, errors = self.run_tool("inventory", "--record", str(record), environment=environment)
        self.assertEqual(code, 0, errors)
        return record

    def test_every_failed_lookup_stops_the_inventory(self):
        for lookup in ("get deployments.apps", "get persistentvolumeclaims", "get persistentvolumes", "get clusters",
                       "get certificates", "get services", "describe-volumes --volume-ids vol-0b2"):
            with self.subTest(lookup=lookup):
                self.fake.fail = lookup
                code, _, errors = self.run_tool("inventory", "--record", str(self.directory / "failed"))
                self.assertEqual(code, 1)
                self.assertIn("failed", errors)
                self.assertFalse((self.directory / "failed").exists())

    def test_deletion_removes_exactly_the_inventory_by_uid_in_order(self):
        record = self.inventory()
        code, output, errors = self.delete(record)
        self.assertEqual(code, 0, errors)
        self.assertIn("Deleted the approved resources.", output)
        self.assertEqual(self.fake.deletions(), FULL)
        expected = json.loads(record.read_text())
        self.assertEqual([document["preconditions"]["uid"] for document in self.fake.documents],
                         ["certificate-1", "service-1", "cronjob-1", "deployment-1", "cluster-keycloak", "cluster-trove",
                          "claim-keycloak", "claim-trove"])
        # Kubernetes deletes the dependents first, so a deleted workload has no Pods left.
        self.assertEqual({document["propagationPolicy"] for document in self.fake.documents}, {"Foreground"})
        self.assertEqual(expected["artifact_bucket"], "trove-staging-artifacts-abc123")
        self.assertEqual(self.fake.ebs, {})
        self.assertEqual(self.fake.objects["persistentvolumeclaims"], {})
        # Every request is bounded, the removal of the objects by what remains of the command's time.
        for command, timeout in self.fake.calls:
            self.assertIsNotNone(timeout, command)
            self.assertLessEqual(timeout, 3600 if command[1:3] == ["s3", "rm"] else retire.REQUEST_SECONDS, command)
        removal, = [(command, timeout) for command, timeout in self.fake.calls if command[1:3] == ["s3", "rm"]]
        self.assertEqual(removal[0], ["aws", "s3", "rm", "s3://trove-staging-artifacts-abc123", "--recursive", "--only-show-errors",
                                      "--cli-connect-timeout", "10", "--cli-read-timeout", "60", "--output", "json"])
        self.assertGreater(removal[1], retire.REQUEST_SECONDS)
        # The approved bucket is empty, and the backup bucket keeps its objects.
        self.assertEqual(self.fake.buckets, {IDENTITY["artifact_bucket"]: set(),
                                             "trove-staging-backups-abc123": {"artifacts/studies/s1/artifacts/a1.json"}})

    def test_each_failing_deletion_stops_the_command(self):
        record = self.inventory()
        state = copy.deepcopy((self.fake.objects, self.fake.ebs))
        for index, failing in enumerate(FULL):
            with self.subTest(failing=failing):
                self.fake.objects, self.fake.ebs = copy.deepcopy(state)
                code, _, errors = self.delete(record, fail=failing)
                self.assertEqual(code, 1)
                self.assertIn("failed", errors)
                self.assertEqual(self.fake.deletions(), FULL[:index + 1])

    def test_every_failed_lookup_stops_the_deletion(self):
        record = self.inventory()
        state = copy.deepcopy((self.fake.objects, self.fake.ebs))
        for lookup, after, deleted in (("get deployments.apps", None, 0), ("get certificates", None, 0),
                                       ("get persistentvolumes", "services/traefik", 2),
                                       ("get clusters.postgresql.cnpg.io trove-db", "clusters/trove-db", 6),
                                       ("describe-volumes --volume-ids vol-0b2", None, 8)):
            with self.subTest(lookup=lookup):
                self.fake.objects, self.fake.ebs = copy.deepcopy(state)

                def fail(fake, lookup=lookup):
                    fake.fail = lookup

                code, _, errors = self.delete(record, fail=None if after else lookup, after={after: fail} if after else {})
                self.assertEqual(code, 1)
                self.assertIn("failed", errors)
                self.assertEqual(self.fake.deletions(), FULL[:deleted])

    def test_changed_identities_stop_before_the_next_deletion(self):
        def replaced_cluster(fake):
            fake.objects["clusters"]["trove-db"]["metadata"]["uid"] = "cluster-new"

        def replaced_workload(fake):
            fake.objects["deployments"]["trove-server"]["metadata"]["uid"] = "deployment-new"

        def new_workload(fake):
            fake.objects["jobs"]["debug"] = item("Job", "debug", "job-9")

        def new_claim(fake):
            fake.objects["persistentvolumeclaims"]["restore-check-1"] = claim("restore-check-1", "claim-9", None, "pv-9")

        def changed_owner(fake):
            fake.objects["persistentvolumeclaims"]["trove-db-1"]["metadata"]["ownerReferences"] = []

        def deleted_by_kubernetes(fake):
            fake.objects["persistentvolumes"]["pv-trove"]["spec"]["persistentVolumeReclaimPolicy"] = "Delete"

        def other_handle(fake):
            fake.objects["persistentvolumes"]["pv-keycloak"]["spec"]["csi"]["volumeHandle"] = "vol-0c3"

        record = self.inventory()
        state = copy.deepcopy((self.fake.objects, self.fake.ebs))
        for change, message in ((replaced_cluster, "cluster trove-db"), (replaced_workload, "workload deployments.apps/trove-server"),
                                (new_workload, "workload jobs.batch/debug"), (new_claim, "claim restore-check-1"),
                                (changed_owner, "claim trove-db-1"), (deleted_by_kubernetes, "volume pv-trove"),
                                (other_handle, "volume pv-keycloak")):
            for after, deleted in ((None, 0), ("services/traefik", 2), ("deployments/trove-server", 4)):
                with self.subTest(change=change.__name__, after=after):
                    self.fake.objects, self.fake.ebs = copy.deepcopy(state)
                    if after is None:
                        change(self.fake)
                    elif change is replaced_workload and deleted == 4:
                        continue
                    code, _, errors = self.delete(record, after={after: change} if after else {})
                    self.assertEqual(code, 1)
                    self.assertIn(message, errors)
                    self.assertEqual(self.fake.deletions(), FULL[:deleted])

    def test_a_volume_attached_between_the_checks_stops_before_its_deletion(self):
        record = self.inventory()

        def attach(fake):
            fake.ebs["vol-0b2"]["states"] = ["available", "in-use"]

        code, _, errors = self.delete(record, after={"persistentvolumeclaims/trove-db-1": attach})
        self.assertEqual(code, 1)
        self.assertIn("vol-0b2 of keycloak-db-1 is in-use", errors)
        self.assertEqual(self.fake.deletions(), FULL[:9])
        # Any other state stops before the first volume.
        self.fake.ebs = {"vol-0a1": {"claim": "trove-db-1", "states": ["available"]},
                         "vol-0b2": {"claim": "keycloak-db-1", "states": ["detaching"]}}
        code, _, errors = self.delete(record)
        self.assertEqual(code, 1)
        self.assertIn("vol-0b2 of keycloak-db-1 is detaching", errors)
        self.assertEqual(self.fake.deletions(), FULL[:8])

    def test_a_volume_bound_again_during_the_volume_deletions_is_kept(self):
        record = self.inventory()
        self.delete(record, fail="describe-volumes")
        state = copy.deepcopy((self.fake.objects, self.fake.ebs))

        def bound_elsewhere(fake):
            fake.objects["persistentvolumes"]["pv-keycloak"]["spec"]["claimRef"] = {"namespace": "other", "name": "data", "uid": "c"}

        def handle_reused(fake):
            fake.objects["persistentvolumes"]["pv-new"] = item("PersistentVolume", "pv-new", "pv-9", spec={
                "claimRef": {"namespace": "other", "name": "data", "uid": "c"},
                "awsElasticBlockStore": {"volumeID": "aws://us-west-2a/vol-0b2"}})

        def new_claim(fake):
            fake.objects["persistentvolumeclaims"]["restore-check-1"] = claim("restore-check-1", "claim-9", None, "pv-9")

        for after, change, message, deleted in (
                ("vol-0a1", bound_elsewhere, "volume pv-keycloak", 9), ("vol-0a1", handle_reused, "volume pv-new", 9),
                ("vol-0b2", new_claim, "claim restore-check-1", 10)):
            with self.subTest(change=change.__name__):
                self.fake.objects, self.fake.ebs = copy.deepcopy(state)
                code, _, errors = self.delete(record, fail=None, after={f"delete-volume --volume-id {after}": change})
                self.assertEqual(code, 1)
                self.assertIn(message, errors)
                self.assertEqual(self.fake.deletions(), FULL[:deleted])
                self.assertEqual(len(self.fake.buckets[IDENTITY["artifact_bucket"]]), 2)

    def test_a_volume_description_without_a_state_stops_before_the_next_deletion(self):
        record = self.inventory()
        self.delete(record, fail="describe-volumes")
        self.assertEqual(self.fake.objects["persistentvolumeclaims"], {})
        state = copy.deepcopy(self.fake.ebs)
        # The first pass, then the second pass of the second volume, after the first one was deleted.
        for states, deleted in ((["MISSING"], 8), ([None], 8), (["available", "MISSING"], 9), (["available", None], 9)):
            with self.subTest(states=states):
                self.fake.ebs = copy.deepcopy(state)
                self.fake.ebs["vol-0b2"]["states"] = list(states)
                code, _, errors = self.delete(record, fail=None)
                self.assertEqual(code, 1)
                self.assertIn("described the EBS volume vol-0b2 without a state", errors)
                self.assertEqual(self.fake.deletions(), FULL[:deleted])
                self.assertEqual(self.fake.buckets[IDENTITY["artifact_bucket"]], {"studies/s1/artifacts/a1.json",
                                                                                  "studies/s2/artifacts/a2.bin"})

    def test_a_repeated_deletion_refuses_a_recorded_volume_that_was_bound_again(self):
        record = self.inventory()
        self.delete(record, fail="describe-volumes")
        self.assertEqual(self.fake.objects["persistentvolumeclaims"], {})
        state = copy.deepcopy((self.fake.objects, self.fake.ebs))
        volumes = ("persistentvolumes",)

        def released(fake):
            fake.objects[volumes[0]]["pv-trove"]["spec"]["claimRef"] = None

        def bound_elsewhere(fake):
            fake.objects[volumes[0]]["pv-trove"]["spec"]["claimRef"] = {"namespace": "other", "name": "data", "uid": "claim-9"}

        def handle_reused(fake):
            del fake.objects[volumes[0]]["pv-trove"]
            fake.objects[volumes[0]]["pv-new"] = item("PersistentVolume", "pv-new", "pv-9", spec={
                "claimRef": {"namespace": "other", "name": "data", "uid": "claim-9"},
                "persistentVolumeReclaimPolicy": "Retain", "csi": {"driver": "ebs.csi.aws.com", "volumeHandle": "vol-0a1"}})

        for change, message in ((released, "volume pv-trove"), (bound_elsewhere, "volume pv-trove"), (handle_reused, "volume pv-new")):
            with self.subTest(change=change.__name__):
                self.fake.objects, self.fake.ebs = copy.deepcopy(state)
                change(self.fake)
                code, _, errors = self.delete(record, fail=None)
                self.assertEqual(code, 1)
                self.assertIn(message, errors)
                self.assertEqual([item for item in self.fake.deletions() if not item.startswith("/")], [])
        # A recorded volume that is gone is no reason to stop.
        self.fake.objects, self.fake.ebs = copy.deepcopy(state)
        del self.fake.objects["persistentvolumes"]["pv-trove"]
        code, _, errors = self.delete(record, fail=None)
        self.assertEqual(code, 0, errors)
        self.assertEqual(self.fake.ebs, {})

    def test_a_repeated_deletion_finishes_after_a_partial_one(self):
        record = self.inventory()
        # The Keycloak database, its claim and its longer claim name are gone, the Trove database is not.
        code, _, _ = self.delete(record, fail="clusters/trove-db")
        self.assertEqual(code, 1)
        self.assertEqual(set(self.fake.objects["persistentvolumeclaims"]), {"trove-db-1"})
        self.fake.removed.clear()
        code, _, errors = self.delete(record, fail=None)
        self.assertEqual(code, 0, errors)
        self.assertEqual(self.fake.deletions(), FULL)
        self.assertEqual(self.fake.removed, [FULL[5], *FULL[8:]])
        self.assertEqual(self.fake.ebs, {})
        # A third run after a complete one only empties the bucket again.
        self.fake.removed.clear()
        code, _, errors = self.delete(record)
        self.assertEqual(code, 0, errors)
        self.assertEqual(self.fake.removed, FULL[-1:])

    def test_waits_and_requests_end_at_their_time_limits(self):
        record = self.inventory()
        self.fake.stuck = {"traefik"}
        self.enterContext(patch.object(retire, "POLL_SECONDS", 0.01))
        code, _, errors = self.run_tool("--timeout-seconds", "0.2", "delete", "--record", str(record),
                                        "--sha256", hashlib.sha256(record.read_bytes()).hexdigest())
        self.assertEqual(code, 1)
        self.assertIn("time limit", errors)
        self.assertEqual(self.fake.deletions(), FULL[:2])
        self.fake.stuck = set()
        code, _, errors = self.delete(record, hang="delete --raw /apis/batch")
        self.assertEqual(code, 1)
        self.assertIn("did not finish in time", errors)
        self.assertEqual(self.fake.deletions(), FULL[:3])

    def test_the_removal_of_the_objects_has_what_remains_of_the_time_limit(self):
        record = self.inventory()
        state = copy.deepcopy((self.fake.objects, self.fake.ebs))

        class Clock:
            now = 1000.0

            def __call__(self):
                return self.now

        # Ten deletions of two seconds each leave 10 of 30 seconds, ten of three seconds none.
        for cost, hang, removal in ((2, None, 10), (2, "s3 rm", 10), (3, None, None)):
            with self.subTest(cost=cost, hang=hang):
                self.fake.objects, self.fake.ebs = copy.deepcopy(state)
                clock = Clock()
                with patch.object(retire, "clock", clock):
                    code, _, errors = self.delete(record, "--timeout-seconds", "30", hang=hang, clock=clock, cost=cost)
                self.assertEqual(code, 0 if removal and not hang else 1, errors)
                timeouts = [timeout for command, timeout in self.fake.calls if command[1:3] == ["s3", "rm"]]
                self.assertEqual(timeouts, [removal] if removal else [])
                self.assertIn("aws s3 rm did not finish in time" if hang else "time limit" if not removal else "", errors)

    def test_time_limits_and_records_must_be_bounded(self):
        for value in ("nan", "inf", "-inf", "0", "-1"):
            with self.subTest(value=value), contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                retire.main(["--environment", "staging", "--timeout-seconds", value, "inventory", "--record", "x"])
        pipe = self.directory / "pipe"
        os.mkfifo(pipe)
        for path in (pipe, self.directory):
            with self.subTest(path=path.name):
                code, _, errors = self.run_tool("delete", "--record", str(path), "--sha256", "0" * 64)
                self.assertEqual(code, 1)
                self.assertIn("not a regular file", errors)
        self.assertEqual(self.fake.calls, [])
        large = self.directory / "large.json"
        large.write_bytes(b" " * 11)
        with patch.object(retire, "RECORD_BYTES", 10):
            code, _, errors = self.run_tool("delete", "--record", str(large), "--sha256", hashlib.sha256(large.read_bytes()).hexdigest())
        self.assertEqual(code, 1)
        self.assertIn("larger than 10 bytes", errors)
        # The reader asks for at most one byte more than the limit.
        sizes, fdopen = [], os.fdopen

        def recording(*arguments, **options):
            file = fdopen(*arguments, **options)
            read = file.read
            file.read = lambda size=-1: sizes.append(size) or read(size)
            return file

        with patch.object(retire.os, "fdopen", recording):
            self.run_tool("delete", "--record", str(large), "--sha256", "0" * 64)
        self.assertEqual(sizes, [retire.RECORD_BYTES + 1])
        # Reading and writing the record end at their time limit.
        slow = lambda *arguments, **options: time.sleep(5)  # noqa: E731
        with patch.object(retire, "REQUEST_SECONDS", 0.05):
            with patch.object(retire.os, "open", slow):
                code, _, errors = self.run_tool("delete", "--record", str(large), "--sha256", "0" * 64)
            self.assertEqual(code, 1)
            self.assertIn("Reading the record", errors)
            with patch.object(Path, "open", slow):
                code, _, errors = self.run_tool("inventory", "--record", str(self.directory / "slow.json"))
            self.assertEqual(code, 1)
            self.assertIn("Writing the record", errors)
        self.assertEqual(self.fake.deletions(), [])

    def test_deletion_requires_the_approved_record_of_this_environment(self):
        record = self.inventory()
        digest = hashlib.sha256(record.read_bytes()).hexdigest()
        self.assertIn("not the approved one", self.run_tool("delete", "--record", str(record), "--sha256", "0" * 64)[2])
        self.assertIn("environment staging", self.run_tool("delete", "--record", str(record), "--sha256", digest,
                                                           environment="production")[2])
        for field, value in (("artifact_bucket", "trove-staging-artifacts-def456"), ("endpoint", "https://OTHER"),
                             ("account", "444455556666")):
            with self.subTest(field=field):
                self.identity = IDENTITY | {field: value}
                code, _, errors = self.delete(record)
                self.assertEqual(code, 1)
                self.assertIn("another environment, cluster or artifact bucket", errors)
                self.assertEqual(self.fake.deletions(), [])


class GuideTests(unittest.TestCase):
    def test_a_runtime_rebuild_deletes_only_the_certificate_and_the_service(self):
        """Step 3 of a rebuild keeps the databases, volumes and artifacts, so it runs exactly these commands."""
        steps = (ROOT / "AWS.md").read_text().split("\n#### Rebuild Steps\n", 1)[1].split("\n#### ", 1)[0]
        step = steps.split("\n3. ", 1)[1].split("\n4. ", 1)[0]
        # Every line with three or more backticks or tildes, also in a quote or list, opens or closes one of three Bash blocks.
        lines = step.splitlines()
        fences = [index for index, line in enumerate(lines) if re.search(r"`{3,}|~{3,}", line)]
        self.assertEqual([lines[index] for index in fences], ["   ```bash", "   ```"] * 3)
        blocks = [textwrap.dedent("\n".join(lines[start + 1:end])) for start, end in zip(fences[::2], fences[1::2])]
        # Outside them, no line is indented as far as code in the list item, so no indented code block holds another command.
        inside = {index for start, end in zip(fences[::2], fences[1::2]) for index in range(start, end + 1)}
        self.assertFalse([line for index, line in enumerate(lines) if index not in inside and re.match(r" {4}|\t", line)])
        self.assertEqual([line for block in blocks for line in block.splitlines()], [
            "kubectl get persistentvolume -o custom-columns=CLAIM:.spec.claimRef.name,VOLUME:.spec.csi.volumeHandle,"
            "POLICY:.spec.persistentVolumeReclaimPolicy | tee \"$WORK/volumes.txt\"",
            'cluster_mode --cluster-teardown plan -destroy -var-file="$CLUSTER_VARS" -out="$WORK/cluster-off.tfplan"',
            'cluster_mode --cluster-teardown apply "$WORK/cluster-off.tfplan"',
            'certificate=trove-main-tls-cert; [ "$TROVE_ENVIRONMENT" != tlsrehearsal ] || certificate=trove-rehearsal-tls-cert',
            'kubectl delete certificate -n trove "$certificate" --ignore-not-found --request-timeout 60s --timeout 5m',
            "kubectl delete service -n trove traefik --ignore-not-found --request-timeout 60s --timeout 5m",
            "kubectl get service,certificate,challenge --all-namespaces",
            "aws elbv2 describe-load-balancers --region \"$REGION\" --query 'LoadBalancers[].LoadBalancerArn'"])
        # The deletion block selects the environment's Certificate.
        stand_ins = 'kubectl() { echo "kubectl $*"; }\naws() { echo "aws $*"; }\n'
        for environment, name in (("dev", "trove-main-tls-cert"), ("production", "trove-main-tls-cert"),
                                  ("tlsrehearsal", "trove-rehearsal-tls-cert")):
            with self.subTest(environment=environment):
                result = subprocess.run(["bash", "-euc", stand_ins + blocks[2]], capture_output=True, text=True, check=True,
                                        env={"PATH": os.environ["PATH"], "TROVE_ENVIRONMENT": environment, "REGION": "us-west-2"})
                self.assertEqual(result.stdout.splitlines()[:2], [
                    f"kubectl delete certificate -n trove {name} --ignore-not-found --request-timeout 60s --timeout 5m",
                    "kubectl delete service -n trove traefik --ignore-not-found --request-timeout 60s --timeout 5m"])


class FenceTests(unittest.TestCase):
    """Both steps verify the applied state and refuse it without the access fence."""

    def test_an_unfenced_runtime_is_refused_before_any_deletion(self):
        directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        fake = FakeCommands()
        outputs = {"cluster_name": "trove-staging", "cluster_endpoint": IDENTITY["endpoint"],
                   "artifact_bucket": IDENTITY["artifact_bucket"], "runtime_access_fenced": True}
        self.enterContext(patch.object(retire.subprocess, "run", fake))
        self.enterContext(patch.object(retire.reset, "require_cluster",
                                       return_value=(IDENTITY["account"], IDENTITY["endpoint"], "operator")))
        state = self.enterContext(patch.object(retire.reset, "applied_state", return_value=(outputs, {"region": "us-west-2"})))
        self.assertIs(retire.identity, VERIFIED_IDENTITY)

        def run(*arguments):
            errors = io.StringIO()
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(errors):
                return retire.main(["--environment", "staging", *arguments]), errors.getvalue()

        record = directory / "record.json"
        self.assertEqual(run("inventory", "--record", str(record))[0], 0)
        digest = hashlib.sha256(record.read_bytes()).hexdigest()
        missing = {key: value for key, value in outputs.items() if key != "runtime_access_fenced"}
        for fenced in (False, None, "missing"):
            with self.subTest(fenced=fenced):
                state.return_value = (missing if fenced == "missing" else {**outputs, "runtime_access_fenced": fenced},
                                      {"region": "us-west-2"})
                fake.calls.clear()
                code, errors = run("delete", "--record", str(record), "--sha256", digest)
                self.assertEqual(code, 1)
                self.assertIn("does not fence the runtime access", errors)
                self.assertEqual(fake.deletions(), [])
                code, errors = run("inventory", "--record", str(directory / "unfenced.json"))
                self.assertEqual(code, 1)
                self.assertIn("does not fence the runtime access", errors)
                self.assertFalse((directory / "unfenced.json").exists())
        self.assertEqual(fake.calls, [])
        # A failed verification of the cluster or the applied state stops both steps as well.
        state.return_value = (outputs, {"region": "us-west-2"})
        for lookup in ("require_cluster", "applied_state"):
            with self.subTest(lookup=lookup), patch.object(retire.reset, lookup, side_effect=RuntimeError(f"{lookup} failed")):
                code, errors = run("delete", "--record", str(record), "--sha256", digest)
                self.assertEqual(code, 1)
                self.assertIn(f"{lookup} failed", errors)
                code, errors = run("inventory", "--record", str(directory / "unverified.json"))
                self.assertEqual(code, 1)
                self.assertIn(f"{lookup} failed", errors)
                self.assertFalse((directory / "unverified.json").exists())
        self.assertEqual(fake.calls, [])


class IdentityTests(unittest.TestCase):
    def test_the_artifact_bucket_comes_from_the_applied_state_of_the_verified_cluster(self):
        endpoint = IDENTITY["endpoint"]
        outputs = {"cluster_name": "trove-staging", "cluster_endpoint": endpoint, "artifact_bucket": IDENTITY["artifact_bucket"],
                   "runtime_access_fenced": True}
        self.enterContext(patch.object(retire, "deadline", time.monotonic() + 60))
        with patch.object(retire.reset, "require_cluster", return_value=(IDENTITY["account"], endpoint, "operator")):
            for changes, result in (({}, IDENTITY | {"recovery_policy": None}),
                                    ({"recovery_policy": {"mode": "disposable", "window_days": None}},
                                     IDENTITY | {"recovery_policy": {"mode": "disposable", "window_days": None}}),
                                    ({"cluster_endpoint": "https://OTHER"}, "does not describe"),
                                    ({"artifact_bucket": "trove-production-artifacts-abc123"}, "expected the artifacts bucket")):
                with self.subTest(changes=changes), patch.object(
                        retire.reset, "applied_state", return_value=(outputs | changes, {"region": "us-west-2"})):
                    if isinstance(result, dict):
                        self.assertEqual(retire.identity("staging"), result)
                    else:
                        with self.assertRaisesRegex(RuntimeError, result):
                            retire.identity("staging")
        # A lookup that does not answer ends at its time limit.
        with patch.object(retire, "REQUEST_SECONDS", 0.05), patch.object(retire.reset, "require_cluster", lambda _: time.sleep(5)):
            with self.assertRaisesRegex(RuntimeError, "did not finish in time"):
                retire.identity("staging")


if __name__ == "__main__":
    unittest.main()
