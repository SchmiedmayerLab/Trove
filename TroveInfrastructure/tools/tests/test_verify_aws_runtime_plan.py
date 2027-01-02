# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Check the AWS saved-plan gate using synthetic plans and a local operator stand-in."""

import base64
import copy
import fcntl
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
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import verify_aws_runtime_plan as validator  # noqa: E402


ROOT = Path(__file__).resolve().parents[2]


ARCHIVE_BYTES = b"synthetic deployment zip bytes"
ARCHIVE_HASH = base64.b64encode(hashlib.sha256(ARCHIVE_BYTES).digest()).decode()
ACCOUNT = "111122223333"
REGION = "us-west-2"
POLICY = {"mode": "bounded", "window_days": 14}
GENERATION = "20000000-0000-4000-8000-000000000002"
PROVISIONING = f"arn:aws:iam::{ACCOUNT}:role/trove-dev-deployer"
DESIRED_POLICY = {"mode": "disposable", "window_days": None}
RUNTIME_OUTPUTS = {"hostname": "dev.trove.example.org", "hosted_zone_id": "Z0123456789EXAMPLE", "cluster_name": "trove-dev"}
BUCKET_OUTPUTS = {"artifact_bucket": "trove-dev-artifacts-example", "backup_bucket": "trove-dev-backups-example"}


def fenced_policy(name, bucket):
    arn = f"arn:aws:s3:::{bucket}"
    objects = f"{arn}/*"
    statements = []
    def deny(sid, actions, resources, condition):
        statements.append({"Sid": sid, "Effect": "Deny", "Principal": "*", "Action": actions, "Resource": resources,
                           "Condition": condition})
    provisioning = {"ArnNotEquals": {"aws:PrincipalArn": PROVISIONING}}
    if name == "artifacts":
        deny("VersioningByProvisioningRoleOnly", "s3:PutBucketVersioning", arn, provisioning)
        deny("WritesByProvisioningRoleOnlyWhileFenced",
             ["s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:DeleteObjectVersion"], objects, provisioning)
    else:
        deny("WritesByBackupRolesOnly", ["s3:PutObject", "s3:AbortMultipartUpload"], objects, provisioning)
        deny("VersionDeletionByProvisioningRoleOnly", ["s3:DeleteObject", "s3:DeleteObjectVersion"], objects, provisioning)
    deny("TransportSecurity", "s3:*", [arn, objects], {"Bool": {"aws:SecureTransport": "false"}})
    return {"Version": "2012-10-17", "Statement": statements}


def resource_values(plan, address):
    # A refresh-only plan has no planned resources and records those of the prior state.
    values = plan["planned_values"] if plan["planned_values"]["root_module"] else plan["prior_state"]["values"]
    return next(resource["values"] for resource in values["root_module"]["resources"] if resource["address"] == address)


def set_flag(plan, name, value, previous):
    plan["variables"][name]["value"] = value
    plan["planned_values"]["outputs"][name]["value"] = value
    plan["output_changes"][name].update(after=value, before=previous)
    if "prior_state" in plan:
        # The JSON prior_state contains refreshed outputs, not the applied ones.
        plan["prior_state"]["values"]["outputs"][name]["value"] = value


def set_policy(plan, policy):
    """Plan another recovery policy, with the archive generation that only bounded recovery has."""
    for name, value in (("recovery_policy", policy), ("archive_generation", GENERATION if policy["mode"] == "bounded" else None)):
        plan["variables"][name]["value"] = value
        plan["planned_values"]["outputs"][name]["value"] = value
        plan["output_changes"][name]["after"] = value


def removal_plan():
    outputs = {"runtime_enabled": False, "runtime_access_fenced": True, "recovery_policy": POLICY,
               "archive_generation": GENERATION}
    resources = []
    changes = []
    for address in sorted(validator.PERSISTENT_INSTANCES):
        values = {"id": address}
        resources.append({"address": address, "mode": "managed", "values": values})
        changes.append({"address": address, "mode": "managed", "change": {
            "actions": ["no-op"], "before": values, "after": values,
        }})
    plan = {
        "errored": False,
        "configuration": {"root_module": {"resources": [
            {"address": validator.BACKUP_BUCKET, "mode": "managed", "expressions": {"force_destroy": {"constant_value": False}}},
        ]}},
        "variables": {name: {"value": value} for name, value in outputs.items()} | {"environment": {"value": "dev"}, "api_access": {"value": "development"}, "region": {"value": REGION}},
        "output_changes": {name: {"before": True if type(value) is bool else value, "after": value, "after_unknown": False} for name, value in outputs.items()},
        "planned_values": {"outputs": {name: {"value": value} for name, value in outputs.items()} | {"account_id": {"value": ACCOUNT}, "region": {"value": REGION}},
                           "root_module": {"resources": resources}},
        "resource_changes": changes,
        "checks": [{"address": {"to_display": "output.runtime_enabled"}, "status": "pass", "instances": [{"status": "pass"}]}],
    }
    for name, output in validator.PERSISTENT_BUCKETS.items():
        bucket = BUCKET_OUTPUTS[output]
        plan["planned_values"]["outputs"][output] = {"value": bucket}
        policy = json.dumps(fenced_policy(name, bucket))
        resource_values(plan, f"aws_s3_bucket.{name}").update(id=bucket, arn=f"arn:aws:s3:::{bucket}")
        resource_values(plan, f"aws_s3_bucket_policy.{name}").update(bucket=bucket, policy=policy)
        resource_values(plan, f"aws_s3_bucket_public_access_block.{name}").update(
            bucket=bucket, block_public_acls=True, block_public_policy=True, ignore_public_acls=True, restrict_public_buckets=True)
        resource_values(plan, f"aws_s3_bucket_server_side_encryption_configuration.{name}").update(bucket=bucket, rule=[{
            "apply_server_side_encryption_by_default": [{"kms_master_key_id": "", "sse_algorithm": "AES256"}],
            "blocked_encryption_types": ["SSE-C"], "bucket_key_enabled": False}])
        resources.extend([
            {"address": f'data.aws_s3_bucket_policy.runtime_fence["{name}"]', "mode": "data",
             "values": {"bucket": bucket, "policy": policy}},
            {"address": f"data.aws_iam_policy_document.{name}", "mode": "data", "values": {"json": policy}},
        ])
    backup = BUCKET_OUTPUTS["backup_bucket"]
    resource_values(plan, validator.BACKUP_LIFECYCLE).update(id=backup, bucket=backup, rule=[{
        "id": "abort-incomplete-uploads", "status": "Enabled", "filter": [{"prefix": None, "and": []}],
        "abort_incomplete_multipart_upload": [{"days_after_initiation": 7}],
        "expiration": [], "noncurrent_version_expiration": [], "transition": [], "noncurrent_version_transition": [],
    }])
    resource_values(plan, "aws_s3_bucket_versioning.backups").update(
        bucket=backup, versioning_configuration=[{"status": "Enabled"}])
    resources.append({"address": "data.aws_caller_identity.current", "mode": "data", "values": {"account_id": ACCOUNT, "arn": f"arn:aws:sts::{ACCOUNT}:assumed-role/trove-dev-deployer/planning"}})
    runtime = {"address": "aws_eks_cluster.this", "mode": "managed", "values": {"id": "fixture"}}
    changes.append({"address": runtime["address"], "mode": "managed", "change": {"actions": ["delete"], "before": runtime["values"], "after": None}})
    plan["prior_state"] = {"values": copy.deepcopy(plan["planned_values"])}
    plan["prior_state"]["values"]["root_module"]["resources"].append(runtime)
    for name, value in RUNTIME_OUTPUTS.items():
        plan["output_changes"][name] = {"before": value, "after": None, "after_unknown": False}
    return plan


def open_backup_policy(plan):
    values = resource_values(plan, validator.BACKUP_POLICY)
    document = json.loads(values["policy"])
    document["Statement"][0]["Condition"]["ArnNotEquals"]["aws:PrincipalArn"] = [PROVISIONING] + [
        f"arn:aws:iam::{ACCOUNT}:role/trove-dev-{role}" for role in ("trove-db-backup", "keycloak-db-backup", "artifact-backup")]
    values["policy"] = json.dumps(document)
    resource_values(plan, "data.aws_iam_policy_document.backups")["json"] = values["policy"]


def open_artifact_policy(plan):
    values = resource_values(plan, "aws_s3_bucket_policy.artifacts")
    document = json.loads(values["policy"])
    document["Statement"] = [statement for statement in document["Statement"]
                             if statement["Sid"] != "WritesByProvisioningRoleOnlyWhileFenced"]
    values["policy"] = json.dumps(document)
    resource_values(plan, "data.aws_iam_policy_document.artifacts")["json"] = values["policy"]


def plan_change(plan, address):
    return next(resource["change"] for resource in plan["resource_changes"] if resource["address"] == address)


def setup_plan():
    plan = removal_plan()
    set_flag(plan, "runtime_enabled", True, None)
    set_flag(plan, "runtime_access_fenced", False, None)
    plan.pop("prior_state")
    open_backup_policy(plan)
    open_artifact_policy(plan)
    for name in ("recovery_policy", "archive_generation"):
        plan["output_changes"][name]["before"] = None
    for name in RUNTIME_OUTPUTS:
        plan["output_changes"].pop(name)
    for resource in plan["resource_changes"]:
        if resource["mode"] == "managed":
            resource["change"].update(actions=["create"], before=None)
    values = {"filename": "./.terraform/deploy-function.zip", "source_code_hash": ARCHIVE_HASH}
    plan["planned_values"]["root_module"]["resources"].append({"address": "aws_lambda_function.deploy", "mode": "managed", "values": values})
    plan["resource_changes"].append({"address": "aws_lambda_function.deploy", "mode": "managed", "change": {"actions": ["create"], "before": None, "after": values}})
    return plan


def restoration_plan(api_access="development"):
    plan = removal_plan()
    for name in RUNTIME_OUTPUTS:
        plan["output_changes"].pop(name)
    set_flag(plan, "runtime_enabled", True, False)
    plan["variables"]["api_access"]["value"] = api_access
    prior = plan["prior_state"]["values"]["root_module"]["resources"]
    prior.pop()
    plan["resource_changes"].pop()
    for address in sorted(validator.expected_runtime(plan, fenced=True)):
        values = {"id": address}
        if address == "aws_lambda_function.deploy":
            values.update(filename="./.terraform/deploy-function.zip", source_code_hash=ARCHIVE_HASH)
        plan["planned_values"]["root_module"]["resources"].append({"address": address, "mode": "managed", "values": values})
        plan["resource_changes"].append({"address": address, "mode": "managed", "change": {"actions": ["create"], "before": None, "after": values}})
    return plan


def add_certificate_publisher_creation(plan):
    arn = f"arn:aws:secretsmanager:{REGION}:{ACCOUNT}:secret:tls-certificate-AbCd12"
    generation = "fixture-generation"
    plan["variables"]["certificate_secret_arn"] = {"value": arn}
    plan["variables"]["certificate_publisher_generation"] = {"value": generation}
    plan["planned_values"]["outputs"]["certificate_publisher_generation"] = {"value": generation}
    plan["planned_values"]["outputs"]["hostname"] = {"value": RUNTIME_OUTPUTS["hostname"]}
    plan["planned_values"]["root_module"]["resources"].append({
        "address": "data.aws_secretsmanager_secret.certificate[0]", "mode": "data",
        "values": {"arn": arn, "policy": json.dumps(validator.retained_policy(arn, "dev")),
                   "tags": {"Environment": "dev", "Hostname": RUNTIME_OUTPUTS["hostname"],
                            "managed-by": "external-secrets"}}})
    for address in validator.CERTIFICATE_RUNTIME:
        values = {"id": address}
        if "aws_iam_role_policy." in address:
            values["policy"] = json.dumps(validator.publisher_policy(arn, "dev", RUNTIME_OUTPUTS["hostname"], generation))
        plan["planned_values"]["root_module"]["resources"].append({"address": address, "mode": "managed", "values": values})
        plan["resource_changes"].append({"address": address, "mode": "managed", "change": {"actions": ["create"], "before": None, "after": values}})
    return plan


def existing_setup_plan():
    plan = setup_plan()
    plan["prior_state"] = {"values": copy.deepcopy(plan["planned_values"])}
    set_flag(plan, "runtime_enabled", True, True)
    set_flag(plan, "runtime_access_fenced", False, False)
    plan["output_changes"]["recovery_policy"]["before"] = POLICY
    plan["output_changes"]["archive_generation"]["before"] = GENERATION
    for resource in plan["resource_changes"]:
        change = resource["change"]
        change.update(actions=["no-op"], before=change["after"])
    return plan


def spend_limit_plan(missing=None):
    """An ordinary plan after the second budget stage, with the drift and creations that a provider plan recorded."""
    recorded = json.loads((Path(__file__).parent / "fixtures/spend-limit-removals-plan.json").read_text())
    plan = existing_setup_plan()
    for section in ("prior_state", "planned_values"):
        values = plan[section]["values"] if section == "prior_state" else plan[section]
        for address in ("aws_vpc.this", "aws_eks_cluster.this", "aws_route_table.private"):
            values["root_module"]["resources"].append({"address": address, "mode": "managed", "values": {"id": address}})
    plan["resource_changes"].append({"address": "aws_vpc.this", "mode": "managed", "change": {
        "actions": ["no-op"], "before": {"id": "aws_vpc.this"}, "after": {"id": "aws_vpc.this"}, "after_unknown": {}}})
    plan["resource_changes"].append({"address": "aws_route_table.private", "mode": "managed", "change": {
        "actions": ["update"], "before": {"id": "aws_route_table.private"}, "after": {"id": "aws_route_table.private"},
        "after_unknown": {"route": True}}})
    plan["resource_drift"] = [item for item in recorded["resource_drift"] if missing is None or item["address"] in missing]
    for item in recorded["resource_changes"]:
        if missing is not None and item["address"] not in missing:
            continue
        plan["resource_changes"].append(item)
        plan["planned_values"]["root_module"]["resources"].append({
            "address": item["address"], "mode": "managed", "values": item["change"]["after"]})
    plan["output_changes"]["load_balancer_addresses"] = {"before": ["192.0.2.1", "192.0.2.2"], "after_unknown": True}
    return plan


def stopped_removal_plan():
    """The outputs of a removal that stopped are those of a disabled runtime, while the state keeps what is left."""
    plan = removal_plan()
    plan["output_changes"]["runtime_enabled"]["before"] = False
    for name in RUNTIME_OUTPUTS:
        plan["output_changes"].pop(name)
    for address in ("aws_vpc.this", "aws_subnet.private[1]", "aws_security_group.endpoints", 'aws_iam_role.workload["server"]'):
        values = {"id": address}
        plan["prior_state"]["values"]["root_module"]["resources"].append({"address": address, "mode": "managed", "values": values})
        plan["resource_changes"].append({"address": address, "mode": "managed", "change": {
            "actions": ["delete"], "before": values, "after": None}})
    return plan


def add_remaining_publisher(plan):
    """Add the publisher role that a stopped removal has left, whose applied outputs are already null."""
    source = add_certificate_publisher_creation(restoration_plan())
    for name in ("certificate_secret_arn", "certificate_publisher_generation"):
        plan["variables"][name] = source["variables"][name]
        value = source["variables"][name]["value"]
        plan["planned_values"]["outputs"][name] = {"value": value}
        plan["output_changes"][name] = {"before": value, "after": value, "after_unknown": False}
    store = next(resource for resource in source["planned_values"]["root_module"]["resources"]
                 if resource["address"] == "data.aws_secretsmanager_secret.certificate[0]")
    values = {"name": "fixture-publisher", "unique_id": "AROA" + "1" * 17, "arn": f"arn:aws:iam::{ACCOUNT}:role/fixture-publisher"}
    role = {"address": 'aws_iam_role.workload["certificate-publisher"]', "mode": "managed"}
    plan["prior_state"]["values"]["root_module"]["resources"] += [store, role | {"values": values}]
    plan["resource_changes"].append(role | {"change": {"actions": ["delete"], "before": values, "after": None}})
    return plan


def reopening_plan():
    plan = restoration_plan()
    set_flag(plan, "runtime_enabled", True, True)
    set_flag(plan, "runtime_access_fenced", False, True)
    hostname = "dev.trove.example.org"
    zone = "Z0123456789EXAMPLE"
    addresses = ["192.0.2.1", "192.0.2.2"]
    role = f"arn:aws:iam::{ACCOUNT}:role/trove-dev-deploy"
    resource_values(plan, "aws_eks_cluster.this")["name"] = "trove-dev"
    resource_values(plan, "aws_iam_role.deploy_function")["arn"] = role
    for index, address in enumerate(addresses):
        resource_values(plan, f"aws_eip.load_balancer[{index}]")["public_ip"] = address
    for name, value in (("hostname", hostname), ("hosted_zone_id", zone)):
        plan["output_changes"][name] = {"before": value, "after": value, "after_unknown": False}
        plan["planned_values"]["outputs"][name] = {"value": value}
    plan["prior_state"]["values"] = copy.deepcopy(plan["planned_values"])
    for resource in plan["resource_changes"]:
        resource["change"].update(actions=["no-op"], before=resource["change"]["after"])
    access = {
        "aws_route53_record.hostname": {"name": hostname, "zone_id": zone, "type": "A", "ttl": 300, "records": addresses},
        "aws_eks_access_entry.deploy_function": {"cluster_name": "trove-dev", "principal_arn": role, "type": "STANDARD", "kubernetes_groups": ["trove-deployment"]},
    }
    for address, values in access.items():
        plan["planned_values"]["root_module"]["resources"].append({"address": address, "mode": "managed", "values": values})
        plan["resource_changes"].append({"address": address, "mode": "managed", "change": {"actions": ["create"], "before": None, "after": values}})
    for name in ("artifacts", "backups"):
        address = f"aws_s3_bucket_policy.{name}"
        values = resource_values(plan, address)
        before = copy.deepcopy(values)
        policy = json.loads(values["policy"])
        if name == "artifacts":
            policy["Statement"] = [statement for statement in policy["Statement"] if statement["Sid"] != "WritesByProvisioningRoleOnlyWhileFenced"]
        else:
            policy["Statement"][0]["Condition"]["ArnNotEquals"]["aws:PrincipalArn"] = [PROVISIONING] + [
                f"arn:aws:iam::{ACCOUNT}:role/trove-dev-{role}" for role in ("trove-db-backup", "keycloak-db-backup", "artifact-backup")]
        values["policy"] = json.dumps(policy)
        next(resource["change"] for resource in plan["resource_changes"] if resource["address"] == address).update(
            actions=["update"], before=before, after=values)
        resource_values(plan, f"data.aws_iam_policy_document.{name}")["json"] = values["policy"]
    return plan


def initial_fence_plan():
    plan = reopening_plan()
    before = plan["prior_state"]["values"]
    plan["prior_state"]["values"] = copy.deepcopy(plan["planned_values"])
    plan["planned_values"] = before
    set_flag(plan, "runtime_access_fenced", True, False)
    for resource in plan["resource_changes"]:
        change = resource["change"]
        change["before"], change["after"] = change["after"], change["before"]
        if change["actions"] == ["create"]:
            change["actions"] = ["delete"]
    return plan


def refresh_plan():
    plan = restoration_plan()
    set_flag(plan, "runtime_enabled", True, True)
    set_flag(plan, "runtime_access_fenced", False, False)
    open_backup_policy(plan)
    open_artifact_policy(plan)
    plan["prior_state"]["values"] = copy.deepcopy(plan["planned_values"])
    return as_refresh_only(plan)


def as_refresh_only(plan):
    """OpenTofu 1.13.9 writes the planned outputs, but neither planned resources nor resource changes."""
    plan.pop("resource_changes", None)
    plan["planned_values"]["root_module"] = {}
    return plan


def certificate_refresh_plan():
    """The refresh-only plan of an open runtime with its certificate publisher."""
    plan = add_certificate_publisher_creation(existing_setup_plan())
    generation = plan["variables"]["certificate_publisher_generation"]["value"]
    issuer = f"oidc.eks.{REGION}.amazonaws.com/id/EXAMPLE"
    name = validator.publisher_role_name("dev", generation, issuer)
    role_id = "AROA" + "1" * 17
    role = f"arn:aws:iam::{ACCOUNT}:role/{name}"
    plan["planned_values"]["root_module"]["resources"].append(
        {"address": "aws_eks_cluster.this", "mode": "managed", "values": {"identity": [{"oidc": [{"issuer": "https://" + issuer}]}]}})
    resource_values(plan, 'aws_iam_role.workload["certificate-publisher"]').update(
        name=name, arn=role, unique_id=role_id, permissions_boundary=f"arn:aws:iam::{ACCOUNT}:policy/trove-dev-boundary",
        assume_role_policy=json.dumps(validator.publisher_trust(ACCOUNT, issuer)))
    resource_values(plan, 'aws_iam_role_policy.workload["certificate-publisher"]').update(name="certificate-publisher", role=name)
    for output, value in (("certificate_publisher_role_id", role_id), ("certificate_publisher_role_arn", role)):
        plan["planned_values"]["outputs"][output] = {"value": value}
        plan["output_changes"][output] = {"before": value, "after": value, "after_unknown": False}
    plan["prior_state"]["values"] = copy.deepcopy(plan["planned_values"])
    return as_refresh_only(plan)


def retention_plan():
    plan = reopening_plan()
    set_flag(plan, "runtime_access_fenced", False, False)
    arn = "arn:aws:s3:::" + BUCKET_OUTPUTS["backup_bucket"]
    for address, cluster in validator.DATABASE_POLICIES.items():
        policy = {"Version": "2012-10-17", "Statement": [
            {"Effect": "Allow", "Action": "s3:ListBucket", "Resource": arn},
            {"Effect": "Allow", "Action": ["s3:PutObject", "s3:GetObject", "s3:AbortMultipartUpload"],
             "Resource": f"{arn}/databases/{cluster}*"},
        ]}
        resource_values(plan, address).update(role=f"trove-dev-{cluster}-backup", name=f"{cluster}-backup",
                                              policy=json.dumps(policy))
    plan["prior_state"]["values"] = copy.deepcopy(plan["planned_values"])
    prior = validator.root_resources(plan["prior_state"]["values"])
    rules = prior[validator.BACKUP_LIFECYCLE]["values"]["rule"]
    rules[0].update(id="expire-noncurrent-versions", noncurrent_version_expiration=[{"noncurrent_days": 7}])
    rules.append({"id": "remove-expired-delete-markers", "filter": [{}], "status": "Enabled",
                  "expiration": [{"expired_object_delete_marker": True, "days": None}]})
    for address in {validator.BACKUP_POLICY, *validator.DATABASE_POLICIES}:
        values = prior[address]["values"]
        policy = json.loads(values["policy"])
        if address == validator.BACKUP_POLICY:
            policy["Statement"][0]["Action"].append("s3:DeleteObject")
            policy["Statement"][1]["Action"] = "s3:DeleteObjectVersion"
        else:
            policy["Statement"][1]["Action"].insert(2, "s3:DeleteObject")
        values["policy"] = json.dumps(policy)
    for resource in plan["resource_changes"]:
        address = resource["address"]
        old, new = prior[address]["values"], resource_values(plan, address)
        resource["change"].update(actions=["update" if old != new else "no-op"], before=old, after=new)
    return plan


def protected_fixture():
    plan = existing_setup_plan()
    outputs = plan["planned_values"]["outputs"]
    outputs.update(cluster_name={"value": "trove-dev"}, cluster_endpoint={"value": "https://cluster.example.org"})
    bucket = BUCKET_OUTPUTS["backup_bucket"]
    arn = f"arn:aws:s3:::{bucket}"
    attrs = resource_values(plan, validator.BACKUP_BUCKET)
    attrs.update(bucket=bucket, region=REGION)
    issuer = f"oidc.eks.{REGION}.amazonaws.com/id/EXAMPLE"
    keyring = f"arn:aws:secretsmanager:{REGION}:{ACCOUNT}:secret:source-identity-keyring-AbCd12"
    resource_values(plan, 'aws_secretsmanager_secret.deployment["source-identity-keyring"]')["arn"] = keyring
    responses = {
        "get-bucket-location": {"LocationConstraint": REGION},
        "get-bucket-versioning": {"Status": "Enabled"},
        "get-bucket-policy": {"Policy": resource_values(plan, validator.BACKUP_POLICY)["policy"]},
        "get-bucket-lifecycle-configuration": {"Rules": [{"ID": "abort-incomplete-uploads", "Status": "Enabled",
            "Filter": {}, "AbortIncompleteMultipartUpload": {"DaysAfterInitiation": 7}}]},
        "describe-cluster": {"cluster": {"arn": f"arn:aws:eks:{REGION}:{ACCOUNT}:cluster/trove-dev",
            "endpoint": outputs["cluster_endpoint"]["value"], "identity": {"oidc": {"issuer": "https://" + issuer}}}},
    }
    instances = []
    policies = []
    for index, service in enumerate(("trove-db", "keycloak-db", "trove-artifact-backup")):
        workload = service + "-backup" if index < 2 else "artifact-backup"
        name = "trove-dev-" + workload
        role_id = "AROA" + str(index) * 17
        role_arn = f"arn:aws:iam::{ACCOUNT}:role/{name}"
        outputs[workload.replace("-", "_") + "_role_arn"] = {"value": role_arn}
        boundary = f"arn:aws:iam::{ACCOUNT}:policy/trove-dev-boundary"
        trust = validator.workload_trust(ACCOUNT, issuer, service)
        policy = (validator.database_backup_policy(arn, service) if index < 2 else
                  validator.artifact_backup_policy(arn, "arn:aws:s3:::" + BUCKET_OUTPUTS["artifact_bucket"], keyring))
        responses[name] = {
            "get-role": {"Role": {"Arn": role_arn, "RoleName": name, "Path": "/", "RoleId": role_id,
                "AssumeRolePolicyDocument": trust, "PermissionsBoundary": {"PermissionsBoundaryArn": boundary}}},
            "get-role-policy": {"RoleName": name, "PolicyName": workload, "PolicyDocument": policy},
            "list-role-policies": {"IsTruncated": False, "PolicyNames": [workload]},
            "list-attached-role-policies": {"IsTruncated": False, "AttachedPolicies": []},
        }
        for kind, values in (
                ("aws_iam_role", dict(name=name, path="/", arn=role_arn, unique_id=role_id,
                                      permissions_boundary=boundary, assume_role_policy=json.dumps(trust))),
                ("aws_iam_role_policy", dict(name=workload, role=name, policy=json.dumps(policy)))):
            target = instances if kind == "aws_iam_role" else policies
            target.append({"index_key": workload, "attributes": values.copy()})
            address = f'{kind}.workload["{workload}"]'
            plan["planned_values"]["root_module"]["resources"].append({"address": address, "mode": "managed", "values": values})
            plan["resource_changes"].append({"address": address, "mode": "managed",
                                             "change": {"actions": ["no-op"], "before": values, "after": values}})
    plan["prior_state"]["values"] = copy.deepcopy(plan["planned_values"])
    state = {"version": 4, "lineage": "fixture", "serial": 1, "outputs": copy.deepcopy(outputs),
             "resources": [{"mode": "managed", "type": "aws_iam_role", "name": "workload", "instances": instances},
                           {"mode": "managed", "type": "aws_s3_bucket", "name": "backups",
                            "instances": [{"attributes": attrs.copy()}]}]}
    state["resources"].append({"mode": "managed", "type": "aws_iam_role_policy", "name": "workload", "instances": policies})
    for address in (validator.BACKUP_LIFECYCLE, validator.BACKUP_VERSIONING, validator.BACKUP_POLICY,
                    "aws_s3_bucket.artifacts", 'aws_secretsmanager_secret.deployment["source-identity-keyring"]'):
        kind, name = address.split(".")
        instance = {"attributes": copy.deepcopy(resource_values(plan, address))}
        if "[" in name:
            name = "deployment"
            instance["index_key"] = "source-identity-keyring"
        state["resources"].append({"mode": "managed", "type": kind, "name": name, "instances": [instance]})
    return plan, state, responses


class BackupEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.plan, self.state, self.reads = protected_fixture()
        self.resources = validator.root_resources(self.plan["planned_values"])
        self.identity = {"account": ACCOUNT, "role": PROVISIONING, "region": REGION}
        self.absent = "ReplicationConfigurationNotFoundError"

    def read(self, service, operation, *args):
        if service == "s3api":
            self.assertEqual(args, ("--bucket", BUCKET_OUTPUTS["backup_bucket"], "--expected-bucket-owner", ACCOUNT))
        if service == "iam":
            self.assertEqual(args[0], "--role-name")
            if operation.startswith("list-"):
                self.assertEqual(args[-1], "--no-paginate")
            return self.reads[args[1]][operation]
        return self.reads[operation]

    def evidence(self, **options):
        def absence(bucket, account):
            self.assertEqual((bucket, account), (BUCKET_OUTPUTS["backup_bucket"], ACCOUNT))
            return self.absent
        return validator.backup_retention_evidence(self.read, absence, self.state, self.identity, "dev", self.resources, **options)

    def test_exact_observations_and_bounded_receipt(self):
        receipt = self.evidence()
        self.assertEqual(receipt, self.evidence())
        self.assertIs(receipt.pop("legacy"), False)
        self.assertEqual(set(receipt), {"bucket_sha256", "configuration_sha256", "workloads_sha256"})
        for value in receipt.values():
            self.assertRegex(value, "^[a-f0-9]{64}$")

    def test_rejects_ambiguous_or_incomplete_observations(self):
        for change in (
                lambda: self.identity.update(account="999900001111"),
                lambda: self.state["resources"].append(self.state["resources"][1]),
                lambda: self.state["resources"][1]["instances"][0].update(deposed="old"),
                lambda: self.state["resources"][1]["instances"][0]["attributes"].update(arn="other"),
                lambda: self.state["resources"][0]["instances"][0]["attributes"].update(unique_id="AROA" + "Z"*17),
                lambda: self.reads["get-bucket-location"].update(LocationConstraint="us-east-1"),
                lambda: self.reads["get-bucket-versioning"].update(Status="Suspended"),
                lambda: self.reads["get-bucket-policy"].update(Policy='{"Statement":[],"Statement":[]}'),
                lambda: self.reads["get-bucket-policy"].update(Policy=json.dumps(fenced_policy("backups", BUCKET_OUTPUTS["backup_bucket"]))),
                lambda: self.reads["get-bucket-lifecycle-configuration"].update(NextToken="more"),
                lambda: setattr(self, "absent", "AccessDenied"),
                lambda: setattr(self, "absent", {}),
                lambda: self.resources[validator.BACKUP_BUCKET]["values"].update(id="wrong"),
                lambda: self.resources['aws_iam_role_policy.workload["trove-db-backup"]']["values"].update(policy="{}")):
            with self.subTest(change=change.__code__.co_firstlineno):
                self.setUp()
                change()
                with self.assertRaises(ValueError):
                    self.evidence()

    def test_all_backup_roles_require_exact_identity_and_complete_permissions(self):
        for name in ("trove-db-backup", "keycloak-db-backup", "artifact-backup"):
            role = self.reads["trove-dev-" + name]
            for operation, change in (
                    ("list-role-policies", {"IsTruncated": 0}),
                    ("list-role-policies", {"PolicyNames": [name, "another"]}),
                    ("list-attached-role-policies", {"Marker": "more"}),
                    ("list-attached-role-policies", {"AttachedPolicies": [{}]}),
                    ("get-role-policy", {"PolicyDocument": {}}),
                    ("get-role-policy", {"RoleName": "other"})):
                with self.subTest(name=name, op=operation), patch.dict(role[operation], change), self.assertRaises(ValueError):
                    self.evidence()
            for key in ("PermissionsBoundary", "AssumeRolePolicyDocument", "Arn", "RoleId"):
                with patch.dict(role["get-role"]["Role"], {key: {}}), self.assertRaises(ValueError):
                    self.evidence()

    def test_applied_state_must_be_canonical_and_stable_across_observations(self):
        backend = {"key": "aws/terraform.tfstate", "workspace": "default"}
        binding = {"identity": self.identity, "backend": backend}

        def inspect():
            validator.runtime_backup_evidence(self.plan, ROOT / "terraform/aws", binding, "dev")

        with patch.object(validator, "command_json", side_effect=AssertionError("unexpected read")):
            for change in ({"key": "aws-cluster/terraform.tfstate"}, {"workspace": "other"}):
                with patch.dict(backend, change), self.assertRaises(ValueError):
                    inspect()
        with patch.object(validator, "command_json", side_effect=[self.state, self.state | {"serial": 2}]), \
                patch.object(validator, "backup_retention_evidence", return_value={}), self.assertRaisesRegex(ValueError, "changed"):
            inspect()

    def test_only_the_order_of_check_results_may_differ_between_state_reads(self):
        binding = {"identity": self.identity, "backend": {"key": "aws/terraform.tfstate", "workspace": "default"}}
        self.state["outputs"]["recovery_policy"] = {"value": POLICY}
        self.state["check_results"] = [
            {"object_kind": "resource", "config_addr": "aws_eks_cluster.this", "status": "pass",
             "objects": [{"object_addr": "aws_eks_cluster.this", "status": "pass"}]},
            {"object_kind": "resource", "config_addr": "aws_iam_role.workload", "status": "pass",
             "objects": [{"object_addr": f'aws_iam_role.workload["{name}"]', "status": "pass"}
                         for name in ("artifact-backup", "trove-db-backup")]},
            {"object_kind": "var", "config_addr": "var.environment", "status": "unknown", "objects": None}]

        def inspect(second):
            with patch.object(validator, "command_json", side_effect=[self.state, second]), \
                    patch.object(validator, "backup_retention_evidence", return_value={}):
                return validator.runtime_backup_evidence(self.plan, ROOT / "terraform/aws", binding, "dev")

        def reordered():
            state = copy.deepcopy(self.state)
            state["check_results"].reverse()
            state["check_results"][1]["objects"].reverse()
            return state

        self.assertNotEqual(reordered(), self.state)
        self.assertEqual(inspect(reordered()), inspect(self.state))
        for change in (
                lambda state: state.update(serial=state["serial"] + 1),
                lambda state: state.update(lineage="other"),
                lambda state: state["resources"][0]["instances"][0]["attributes"].update(arn="other"),
                lambda state: state["resources"].reverse(),
                lambda state: state["outputs"].update(added={"value": "other"}),
                lambda state: state["outputs"]["backup_bucket"].update(value="other"),
                lambda state: state["check_results"][0].update(status="fail"),
                lambda state: state["check_results"][1]["objects"][0].update(status="fail"),
                lambda state: state["check_results"][1]["objects"].pop(),
                lambda state: state["check_results"].pop(),
                lambda state: state["check_results"].append(state["check_results"][0]),
                lambda state: state.pop("check_results")):
            state = reordered()
            change(state)
            with self.subTest(change=change.__code__.co_firstlineno), \
                    self.assertRaisesRegex(ValueError, "changed during backup inspection"):
                inspect(state)

    def test_updated_bucket_policy_requires_the_replaced_policy_to_be_live(self):
        binding = {"identity": self.identity, "backend": {"key": "aws/terraform.tfstate", "workspace": "default"}}
        self.state["outputs"]["recovery_policy"] = {"value": POLICY}
        change = plan_change(self.plan, validator.BACKUP_POLICY)
        earlier = json.loads(change["after"]["policy"])
        earlier["Statement"][0]["Condition"]["ArnNotEquals"]["aws:PrincipalArn"].pop()
        change.update(actions=["update"], before=change["after"] | {"policy": json.dumps(earlier)})

        def inspect():
            def command_json(command):
                return self.state if command[0] == "tofu" else self.read(*command[5:])
            with (patch.object(validator, "command_json", side_effect=command_json),
                  patch.object(validator, "absent_bucket_configuration", return_value=self.absent)):
                return validator.runtime_backup_evidence(self.plan, ROOT / "terraform/aws", binding, "dev")

        with self.assertRaisesRegex(ValueError, "differs from the reviewed policy"):
            inspect()
        self.reads["get-bucket-policy"]["Policy"] = json.dumps(earlier)
        self.assertRegex(inspect()["configuration_sha256"], "^[a-f0-9]{64}$")
        change["actions"] = ["no-op"]
        with self.assertRaisesRegex(ValueError, "exact reopened access"):
            inspect()

    def test_strict_lifecycle_and_offline_legacy_shape(self):
        response = self.reads["get-bucket-lifecycle-configuration"]
        rule = response["Rules"][0]
        for change in ({"Filter": {"Prefix": "databases/"}}, {"Status": "Disabled"}, {"Expiration": {"Days": 1}},
                       {"NoncurrentVersionExpiration": {"NoncurrentDays": 7}}, {"Transition": []},
                       {"AbortIncompleteMultipartUpload": {"DaysAfterInitiation": 7.0}}):
            with patch.dict(rule, change), self.assertRaises(ValueError):
                self.evidence()
        rule.update(ID="expire-noncurrent-versions", NoncurrentVersionExpiration={"NoncurrentDays": 7})
        response["Rules"].append({"ID": "remove-expired-delete-markers", "Status": "Enabled",
                                  "Filter": {"Prefix": ""}, "Expiration": {"ExpiredObjectDeleteMarker": True}})
        legacy = validator.root_resources(retention_plan()["prior_state"]["values"])
        for address in (validator.BACKUP_LIFECYCLE, validator.BACKUP_POLICY, *validator.DATABASE_POLICIES):
            self.resources[address] = legacy[address]
        self.reads["get-bucket-policy"]["Policy"] = legacy[validator.BACKUP_POLICY]["values"]["policy"]
        for address, cluster in validator.DATABASE_POLICIES.items():
            self.reads[f"trove-dev-{cluster}-backup"]["get-role-policy"]["PolicyDocument"] = json.loads(
                legacy[address]["values"]["policy"])
        self.assertIs(self.evidence(legacy=True)["legacy"], True)
        with self.assertRaises(ValueError):
            self.evidence()
        response["Rules"][1]["Expiration"]["ExpiredObjectDeleteMarker"] = 1
        with self.assertRaises(ValueError):
            self.evidence(legacy=True)


class RuntimePlanTests(unittest.TestCase):
    def test_backup_inline_lifecycle_is_readback_only(self):
        address = validator.BACKUP_BUCKET
        readback = [{"id": "abort-incomplete-uploads", "enabled": True,
                     "abort_incomplete_multipart_upload_days": 7}]
        for factory in (existing_setup_plan, refresh_plan, retention_plan):
            options = {"retention_transition": True} if factory is retention_plan else {}
            plan = factory()
            planned = resource_values(plan, address)
            previous = validator.root_resources(plan["prior_state"]["values"])[address]["values"]
            planned["lifecycle_rule"] = copy.deepcopy(readback)
            previous["lifecycle_rule"] = copy.deepcopy(readback)
            for resource in plan.get("resource_changes", []):
                if resource["address"] == address:
                    resource["change"].update(before=previous, after=planned)
            validator.verify_runtime_plan(plan, **options)
            for defect in ("configured", "missing-config", "changed", "missing-readback", "drift", "unknown", "inconsistent"):
                # A refresh-only plan has neither changes nor a second snapshot to compare with.
                if factory is refresh_plan and defect in ("changed", "missing-readback", "unknown", "inconsistent"):
                    continue
                candidate = copy.deepcopy(plan)
                config = candidate["configuration"]["root_module"]["resources"][0]
                values = resource_values(candidate, address)
                change = next((resource["change"] for resource in candidate.get("resource_changes", [])
                               if resource["address"] == address), {})
                if defect == "configured":
                    config["expressions"]["lifecycle_rule"] = [{"expiration": {"constant_value": [{"days": 1}]}}]
                elif defect == "missing-config":
                    candidate.pop("configuration")
                elif defect == "changed":
                    values["lifecycle_rule"] = [{"id": "expire", "expiration": [{"days": 1}]}]
                    if change:
                        change["after"] = values
                elif defect == "missing-readback":
                    values.pop("lifecycle_rule")
                elif defect == "drift":
                    candidate["resource_drift"] = [{"address": address, "mode": "managed"}]
                elif defect == "unknown":
                    change["after_unknown"] = {"lifecycle_rule": True}
                else:
                    change["after"] = {"lifecycle_rule": []}
                with self.subTest(factory=factory.__name__, defect=defect), self.assertRaises(ValueError):
                    validator.verify_runtime_plan(candidate, **options)

        plan = setup_plan()
        change = next(resource["change"] for resource in plan["resource_changes"] if resource["address"] == address)
        change["after_unknown"] = {"lifecycle_rule": True}
        validator.verify_runtime_plan(plan, setup=True)
        for defect in ("configured", "planned", "partial-unknown"):
            candidate = copy.deepcopy(plan)
            if defect == "configured":
                candidate["configuration"]["root_module"]["resources"][0]["expressions"]["lifecycle_rule"] = []
            elif defect == "planned":
                resource_values(candidate, address)["lifecycle_rule"] = readback
            else:
                next(r["change"] for r in candidate["resource_changes"] if r["address"] == address)["after_unknown"] = {
                    "lifecycle_rule": [{"expiration": True}]}
            with self.subTest(defect=defect), self.assertRaises(ValueError):
                validator.verify_runtime_plan(candidate, setup=True)

    def test_refresh_only_plans_check_the_refreshed_resources(self):
        role = 'aws_iam_role.workload["certificate-publisher"]'
        policy = 'aws_iam_role_policy.workload["certificate-publisher"]'
        validator.verify_runtime_plan(certificate_refresh_plan(), setup=True)

        def drift(plan, address, values):
            """The refresh read other values, which OpenTofu writes to the prior state and reports as drift."""
            current = resource_values(plan, address)
            before = copy.deepcopy(current)
            current.update(values)
            plan["resource_drift"] = [{"address": address, "mode": "managed", "change": {
                "actions": ["update"], "before": before, "after": copy.deepcopy(current)}}]

        def missing(plan, address):
            resources = plan["prior_state"]["values"]["root_module"]["resources"]
            lost = next(resource for resource in resources if resource["address"] == address)
            resources.remove(lost)
            plan["resource_drift"] = [{"address": address, "mode": "managed", "change": {
                "actions": ["delete"], "before": lost["values"], "after": None}}]

        # The readback of a new role is harmless.
        plan = certificate_refresh_plan()
        drift(plan, role, {"inline_policy": [{"name": "certificate-publisher"}]})
        validator.verify_runtime_plan(plan, setup=True)
        empty = json.dumps({"Version": "2012-10-17", "Statement": []})
        for change, message in (
                (lambda plan: missing(plan, role), "complete expected runtime certificate publisher inventory"),
                (lambda plan: missing(plan, policy), "complete expected runtime certificate publisher inventory"),
                (lambda plan: missing(plan, "aws_eks_cluster.this"), None),
                (lambda plan: missing(plan, "aws_lambda_function.deploy"), "missing managed resource"),
                (lambda plan: missing(plan, validator.BACKUP_BUCKET), "persistent resource inventory"),
                (lambda plan: missing(plan, "aws_s3_bucket_policy.artifacts"), "persistent resource inventory"),
                (lambda plan: drift(plan, role, {"unique_id": "AROA" + "2" * 17}), "separate fenced reconciliation"),
                (lambda plan: drift(plan, role, {"assume_role_policy": empty}), "does not match"),
                (lambda plan: drift(plan, policy, {"policy": empty}), "differs from its exact generation"),
                (lambda plan: drift(plan, validator.BACKUP_POLICY, {"policy": empty}), "free of drift"),
                (lambda plan: drift(plan, validator.BACKUP_LIFECYCLE, {"rule": []}), "free of drift"),
                (lambda plan: plan["prior_state"]["values"]["root_module"]["resources"].append(
                    {"address": "aws_iam_role.other", "mode": "managed", "values": {}}), "known runtime resources")):
            plan = certificate_refresh_plan()
            change(plan)
            with self.subTest(change=change.__code__.co_firstlineno), self.assertRaisesRegex((KeyError, ValueError), message or ""):
                validator.verify_runtime_plan(plan)

    def test_incomplete_plans_are_not_refresh_only(self):
        for factory in (setup_plan, existing_setup_plan, initial_fence_plan, removal_plan, restoration_plan, reopening_plan):
            for section in ("resource_changes", "root_module"):
                plan = factory()
                if section == "root_module":
                    plan["planned_values"]["root_module"] = {}
                else:
                    plan.pop("resource_changes")
                with (self.subTest(factory=factory.__name__, missing=section),
                      self.assertRaisesRegex(ValueError, "neither a complete ordinary plan nor a refresh-only plan")):
                    validator.verify_runtime_plan(plan, operator=True)
        plan = refresh_plan()
        plan.pop("prior_state")
        with self.assertRaises(ValueError):
            validator.verify_runtime_plan(plan)

    def test_flags_from_the_command_line_are_exact_text(self):
        # Every variable that the documented commands set on the command line is declared as a boolean.
        documented = set(re.findall(r"-var=([a-z_]+)=", (ROOT / "AWS.md").read_text()))
        declarations = (ROOT / "terraform/aws/variables.tf").read_text()
        declared = set(re.findall(r'^variable "([a-z_]+)" \{\n(?:  .*\n)*?  type +=  *bool$', declarations, re.MULTILINE))
        self.assertEqual(documented, {"runtime_enabled", "runtime_access_fenced"})
        self.assertLessEqual(documented, declared)
        for factory in (setup_plan, existing_setup_plan, refresh_plan, initial_fence_plan, removal_plan, restoration_plan, reopening_plan):
            for name in sorted(documented):
                plan = factory()
                value = plan["variables"][name]["value"]
                self.assertIs(type(value), bool)
                plan["variables"][name]["value"] = "true" if value else "false"
                with self.subTest(factory=factory.__name__, name=name):
                    validator.verify_runtime_plan(plan, operator=True)
                    self.assertIs(validator.runtime_flag(plan, name), value)
                for other in ("false" if value else "true", "True", "TRUE", "1", "0", "", " true", "null", None, 0, 1, ["true"], {}):
                    plan["variables"][name]["value"] = other
                    with self.subTest(factory=factory.__name__, name=name, other=other), self.assertRaises(ValueError):
                        validator.verify_runtime_plan(plan, operator=True)

    def test_retention_transition_is_offline_and_exact(self):
        validator.verify_runtime_plan(retention_plan(), retention_transition=True)
        for options in ({}, {"setup": True}, {"retention_transition": True, "setup": True}):
            with self.assertRaises(ValueError):
                validator.verify_runtime_plan(retention_plan(), **options)
        for defect in ("legacy", "marker", "filter", "extra", "missing", "unknown", "move", "import",
                       "policy", "role", "drift", "output", "bucket", "fenced", "delete", "versioning"):
            plan = retention_plan()
            changes = {r["address"]: r for r in plan["resource_changes"]}
            entry = changes[validator.BACKUP_LIFECYCLE]
            change = entry["change"]
            role = changes['aws_iam_role_policy.workload["trove-db-backup"]']["change"]
            if defect == "legacy":
                change["before"]["rule"][0]["noncurrent_version_expiration"][0]["noncurrent_days"] = 6
            elif defect == "marker":
                change["after"]["rule"][0]["expiration"] = [{"expired_object_delete_marker": True}]
            elif defect == "filter":
                change["before"]["rule"][1]["filter"] = [{"prefix": "elsewhere/"}]
            elif defect == "extra":
                changes["aws_eks_cluster.this"]["change"]["actions"] = ["update"]
            elif defect == "missing":
                plan["resource_changes"].remove(entry)
            elif defect == "unknown":
                change["after_unknown"] = {"rule": [{"expiration": True}]}
            elif defect == "move":
                entry["previous_address"] = "aws_s3_bucket_lifecycle_configuration.other"
            elif defect == "import":
                change["importing"] = {"id": "other"}
            elif defect == "policy":
                changes[validator.BACKUP_POLICY]["change"]["before"]["policy"] = "{}"
            elif defect == "role":
                role["after"]["role"] = "wrong"
            elif defect == "drift":
                plan["resource_drift"] = [entry]
            elif defect == "output":
                plan["output_changes"]["hostname"]["after"] = "other"
            elif defect == "bucket":
                change["after"]["bucket"] = "other"
            elif defect == "fenced":
                set_flag(plan, "runtime_access_fenced", True, True)
            elif defect == "delete":
                role["after"]["policy"] = role["before"]["policy"]
            else:
                resource_values(plan, "aws_s3_bucket_versioning.backups")["versioning_configuration"] = []
            with self.subTest(defect=defect), self.assertRaises(ValueError):
                validator.verify_runtime_plan(plan, retention_transition=True)

    def test_initial_backup_bucket_name_can_be_deferred_but_rules_cannot(self):
        plan = setup_plan()
        resource_values(plan, "aws_s3_bucket.backups").pop("id")
        for address in (validator.BACKUP_VERSIONING, validator.BACKUP_LIFECYCLE, "aws_s3_bucket_public_access_block.backups",
                        "aws_s3_bucket_server_side_encryption_configuration.backups"):
            resource_values(plan, address).pop("bucket")
        change = next(r["change"] for r in plan["resource_changes"] if r["address"] == validator.BACKUP_LIFECYCLE)
        change.update(after=dict(change["after"], bucket=None), after_unknown={"bucket": True, "id": True})
        validator.verify_runtime_plan(plan, setup=True)
        change["after_unknown"]["rule"] = [{"expiration": True}]
        with self.assertRaises(ValueError):
            validator.verify_runtime_plan(plan, setup=True)

    def test_open_backup_protection_cannot_be_weakened(self):
        for address in (validator.BACKUP_POLICY, validator.BACKUP_VERSIONING, validator.BACKUP_LIFECYCLE):
            for action in ("delete", "update", "forget"):
                plan = existing_setup_plan()
                change = next(r["change"] for r in plan["resource_changes"] if r["address"] == address)
                change["actions"] = [action]
                if address == validator.BACKUP_POLICY and action == "update":
                    change["after"] = change["after"] | {"policy": "{}"}
                with self.subTest(address=address, action=action), self.assertRaises(ValueError):
                    validator.verify_runtime_plan(plan)
        plan = existing_setup_plan()
        document = json.loads(resource_values(plan, validator.BACKUP_POLICY)["policy"])
        document["Statement"][1]["Action"] = "s3:DeleteObjectVersion"
        resource_values(plan, validator.BACKUP_POLICY)["policy"] = json.dumps(document)
        resource_values(plan, "data.aws_iam_policy_document.backups")["json"] = json.dumps(document)
        with self.assertRaisesRegex(ValueError, "exact reopened access"):
            validator.verify_runtime_plan(plan, setup=True)

    def test_ordinary_plans_refuse_backup_expiry_and_drift(self):
        for factory in (setup_plan, existing_setup_plan, refresh_plan, removal_plan, restoration_plan):
            for defect in ("expire", "drift", "abort"):
                plan = factory()
                rule = resource_values(plan, validator.BACKUP_LIFECYCLE)["rule"][0]
                if defect == "expire":
                    rule["noncurrent_version_expiration"] = [{"noncurrent_days": 7}]
                elif defect == "drift":
                    plan["resource_drift"] = [{"address": validator.BACKUP_LIFECYCLE, "mode": "managed",
                                               "change": {"actions": ["update"]}}]
                else:
                    rule["abort_incomplete_multipart_upload"] = []
                with self.subTest(factory=factory.__name__, defect=defect), self.assertRaises(ValueError):
                    validator.verify_runtime_plan(plan, setup=factory in (setup_plan, existing_setup_plan))

    def test_open_tofu_plan_time_data_reads_can_exist_only_in_prior_state(self):
        for factory in (removal_plan, restoration_plan, initial_fence_plan):
            plan = factory()
            planned = plan["planned_values"]["root_module"]["resources"]
            prior = plan["prior_state"]["values"]["root_module"]["resources"]
            prior[:] = [resource for resource in prior if resource["mode"] == "managed"] + [
                copy.deepcopy(resource) for resource in planned if resource["mode"] == "data"]
            planned[:] = [resource for resource in planned if resource["mode"] == "managed"]
            with self.subTest(factory=factory.__name__):
                validator.verify_runtime_plan(plan)
        plan = setup_plan()
        planned = plan["planned_values"]["root_module"]["resources"]
        plan["prior_state"] = {"values": {"root_module": {"resources": [
            resource for resource in planned if resource["mode"] == "data"]}}}
        planned[:] = [resource for resource in planned if resource["mode"] == "managed"]
        binding = {"identity": {"account": ACCOUNT, "region": REGION, "role": PROVISIONING}}
        validator.verify_infrastructure_identity(plan, binding, "dev")
        validator.verify_runtime_plan(plan, setup=True)

    def test_complete_fenced_removal_passes(self):
        validator.verify_runtime_plan(removal_plan())

    def test_bucket_configuration_absence_accepts_only_the_exact_service_error(self):
        aws = ["aws", "--region", REGION, "--output", "json"]
        request = (aws, BUCKET_OUTPUTS["backup_bucket"], ACCOUNT, "get-bucket-replication", "GetBucketReplication",
                   "ReplicationConfigurationNotFoundError")
        absent = "An error occurred (ReplicationConfigurationNotFoundError) when calling the GetBucketReplication operation: synthetic"
        for status, output, error in ((0, "{}", ""), (254, "", "AccessDenied"), (1, "", absent), (254, "{}", absent),
                                      (254, "", absent.replace("GetBucketReplication", "GetBucketPolicy")),
                                      (254, "", absent + "\nAccessDenied"),
                                      (254, "", "aws: [ERROR]: " + absent.replace("ReplicationConfigurationNotFoundError", "AccessDenied")),
                                      (254, "", "aws: [ERROR]: aws: [ERROR]: " + absent), (254, "", "aws: [WARNING]: " + absent),
                                      (254, "", "aws: ERROR: " + absent), (254, "", "AccessDenied " + absent)):
            result = subprocess.CompletedProcess([], status, output, error)
            with self.subTest(status=status, error=error), patch.object(validator.subprocess, "run", return_value=result):
                with self.assertRaises(ValueError):
                    validator.absent_bucket_configuration(*request)
        for error in (absent, f"\naws: [ERROR]: {absent}\n"):
            with self.subTest(error=error), patch.object(validator.subprocess, "run",
                                                         return_value=subprocess.CompletedProcess([], 254, "", error)) as run:
                self.assertEqual(validator.absent_bucket_configuration(*request), "ReplicationConfigurationNotFoundError")
                self.assertEqual(run.call_args.args[0], aws + ["s3api", "get-bucket-replication", "--bucket",
                                                               BUCKET_OUTPUTS["backup_bucket"], "--expected-bucket-owner", ACCOUNT])

    def test_plan_refuses_other_lifecycle_or_any_replication_configuration(self):
        for kind in ("lifecycle_configuration", "replication_configuration"):
            plan = setup_plan()
            plan["planned_values"]["root_module"]["resources"].append({
                "address": f"aws_s3_bucket_{kind}.unexpected", "mode": "managed", "values": {}})
            with self.subTest(kind=kind), self.assertRaisesRegex(ValueError, "no bucket may have replication"):
                validator.verify_runtime_plan(plan, setup=True)

    def test_removal_requires_known_successful_precondition_and_live_readbacks(self):
        for name in validator.PERSISTENT_BUCKETS:
            address = f'data.aws_s3_bucket_policy.runtime_fence["{name}"]'
            for change in ({"actions": ["read"]}, {"actions": ["no-op"], "after_unknown": {"policy": True}}):
                with self.subTest(bucket=name, change=change), self.assertRaisesRegex(ValueError, "deferred"):
                    plan = removal_plan()
                    plan["resource_changes"].append({"address": address, "mode": "data", "change": change})
                    validator.verify_runtime_plan(plan)
            plan = removal_plan()
            live = next(resource for resource in plan["planned_values"]["root_module"]["resources"] if resource["address"] == address)
            live["values"]["policy"] = "{}"
            with self.assertRaisesRegex(ValueError, "already be applied"):
                validator.verify_runtime_plan(plan)
        plan = removal_plan()
        plan["checks"][0]["status"] = "unknown"
        with self.assertRaisesRegex(ValueError, "precondition must have passed"):
            validator.verify_runtime_plan(plan)
        plan = removal_plan()
        plan["checks"][0]["instances"][0]["status"] = "unknown"
        with self.assertRaisesRegex(ValueError, "precondition must have passed"):
            validator.verify_runtime_plan(plan)

    def test_removal_rejects_missing_or_recreated_buckets(self):
        for name in validator.PERSISTENT_BUCKETS:
            address = f"aws_s3_bucket.{name}"
            with self.subTest(bucket=name):
                plan = removal_plan()
                resources = plan["planned_values"]["root_module"]["resources"]
                resources[:] = [resource for resource in resources if resource["address"] != address]
                with self.assertRaisesRegex(ValueError, "persistent resource inventory"):
                    validator.verify_runtime_plan(plan)
                plan = removal_plan()
                change = next(resource["change"] for resource in plan["resource_changes"] if resource["address"] == address)
                change.update(actions=["create"], before=None)
                with self.assertRaisesRegex(ValueError, "cannot add, remove or change"):
                    validator.verify_runtime_plan(plan)
                plan = removal_plan()
                plan["resource_drift"] = [{"address": address}]
                with self.assertRaisesRegex(ValueError, "free of drift"):
                    validator.verify_runtime_plan(plan)

    def test_recreation_cannot_open_fenced_runtime_in_same_plan(self):
        plan = removal_plan()
        for name, value in (("runtime_enabled", True), ("runtime_access_fenced", False)):
            plan["variables"][name]["value"] = value
            plan["planned_values"]["outputs"][name]["value"] = value
            plan["output_changes"][name]["after"] = value
        plan["output_changes"]["runtime_enabled"]["before"] = False
        with self.assertRaisesRegex(ValueError, "previously applied runtime access fence"):
            validator.verify_runtime_plan(plan)

    def test_setup_only_allows_ordinary_non_destructive_changes(self):
        initial = setup_plan()
        validator.verify_runtime_plan(initial, setup=True)
        for actions in (["no-op"], ["update"]):
            plan = existing_setup_plan()
            for resource in plan["resource_changes"]:
                if resource["address"] in validator.RUNTIME_INSTANCES:
                    resource["change"]["actions"] = actions
            validator.verify_runtime_plan(plan, setup=True)
        for change in ({"actions": ["delete"]}, {"actions": ["delete", "create"]}):
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, "verified runtime-removal plan"):
                plan = existing_setup_plan()
                plan_change(plan, "aws_eks_cluster.this").update(change)
                validator.verify_runtime_plan(plan, setup=True)
        plan = existing_setup_plan()
        plan["resource_drift"] = [{"address": "aws_eks_cluster.this", "mode": "managed", "change": {"actions": ["delete"]}}]
        with self.assertRaisesRegex(ValueError, "missing managed resource requires separate reconciliation"):
            validator.verify_runtime_plan(plan, setup=True)
        with self.assertRaisesRegex(ValueError, "enabled runtime with its access fence already open"):
            validator.verify_runtime_plan(removal_plan(), setup=True)

    def test_ordinary_plan_restores_what_the_spend_limit_deleted(self):
        nat, address = "aws_nat_gateway.this", "aws_eip.nat"
        validator.verify_runtime_plan(spend_limit_plan())
        for missing in ({nat, address}, {address, "aws_eip.load_balancer[1]"}, {'aws_vpc_endpoint.interface["sts"]'}):
            with self.subTest(missing=missing):
                validator.verify_runtime_plan(spend_limit_plan(missing))
        # The address of the gateway stays when its release failed. The plan then knows it.
        plan = spend_limit_plan({nat})
        change = plan_change(plan, nat)
        change["after_unknown"].pop("allocation_id")
        change["after"]["allocation_id"] = plan["resource_drift"][0]["change"]["before"]["allocation_id"]
        validator.verify_runtime_plan(plan)
        change["after"]["allocation_id"] = "eipalloc-00000000000000fff"
        with self.assertRaisesRegex(ValueError, "missing managed resource"):
            validator.verify_runtime_plan(plan)

    def test_ordinary_plan_refuses_every_other_missing_resource(self):
        refused = self.assertRaisesRegex(ValueError, "missing managed resource")
        lost = [item["address"] for item in spend_limit_plan()["resource_drift"]]
        self.assertEqual(set(lost), set(validator.SPEND_LIMIT_REMOVALS))
        for address in lost:
            plan = spend_limit_plan()
            plan["resource_changes"] = [item for item in plan["resource_changes"] if item["address"] != address]
            with self.subTest(address=address, defect="not created"), refused:
                validator.verify_runtime_plan(plan)
            plan = spend_limit_plan()
            plan["prior_state"]["values"]["root_module"]["resources"].append(
                {"address": address, "mode": "managed", "values": {"id": "fixture"}})
            with self.subTest(address=address, defect="present"), refused:
                validator.verify_runtime_plan(plan)
        with self.subTest(defect="gateway without its address"), refused:
            validator.verify_runtime_plan(spend_limit_plan({"aws_nat_gateway.this"}))
        others = validator.RUNTIME_INSTANCES - validator.SPEND_LIMIT_REMOVALS.keys() - validator.CERTIFICATE_RUNTIME
        for address in sorted(others | {'aws_secretsmanager_secret.deployment["server-credentials"]'}):
            plan = spend_limit_plan()
            plan["resource_drift"].append({"address": address, "mode": "managed", "change": {
                "actions": ["delete"], "before": {"id": address}, "after": None}})
            # Creating it again does not admit it.
            for resources in (plan["prior_state"]["values"]["root_module"]["resources"], plan["resource_changes"]):
                resources[:] = [item for item in resources if item["address"] != address]
            plan["resource_changes"].append({"address": address, "mode": "managed", "change": {
                "actions": ["create"], "before": None, "after": {"id": address}, "after_unknown": {}}})
            with self.subTest(address=address), refused:
                validator.verify_runtime_plan(plan)
        for options in ({"setup": True}, {"policy_change": True, "desired_policy": POLICY}):
            with self.subTest(options=options), self.assertRaises(ValueError):
                validator.verify_runtime_plan(spend_limit_plan(), **options)
        for change in ({"actions": ["update"]}, {"before": {"id": "fixture"}}):
            plan = spend_limit_plan()
            plan_change(plan, "aws_eip.nat").update(change)
            with self.subTest(change=change), refused:
                validator.verify_runtime_plan(plan)
        source = spend_limit_plan()
        recorded = {item["address"]: item for item in source["resource_changes"] if item["address"] in lost}
        for enabled in (True, False):
            plan = restoration_plan()
            set_flag(plan, "runtime_enabled", True, enabled)
            plan["resource_changes"] = [recorded.get(item["address"], item) for item in plan["resource_changes"]]
            validator.verify_runtime_plan(plan)
            plan["resource_drift"] = source["resource_drift"]
            with self.subTest(fenced=True, enabled=enabled), refused:
                validator.verify_runtime_plan(plan)
        plan = refresh_plan()
        plan["resource_drift"] = source["resource_drift"]
        with self.subTest(refresh=True), refused:
            validator.verify_runtime_plan(plan)

    def test_restored_resources_keep_the_applied_configuration(self):
        endpoint = 'aws_vpc_endpoint.interface["s3"]'
        for address, name, value in (
                ("aws_nat_gateway.this", "subnet_id", "subnet-00000000000000fff"),
                ("aws_nat_gateway.this", "connectivity_type", "private"),
                ("aws_eip.nat", "domain", "standard"),
                ("aws_eip.nat", "customer_owned_ipv4_pool", "ipv4pool-coip-example"),
                ("aws_eip.load_balancer[0]", "tags_all", {"Environment": "dev", "Project": "Trove"}),
                (endpoint, "security_group_ids", ["sg-00000000000000fff"]),
                (endpoint, "subnet_ids", ["subnet-00000000000000fff"]),
                (endpoint, "private_dns_enabled", False),
                (endpoint, "service_name", "com.amazonaws.us-west-2.ec2"),
                (endpoint, "policy", '{"Statement":[{"Action":"*","Effect":"Allow","Principal":"*","Resource":"*"}]}'),
                (endpoint, "dns_options", [{"private_dns_only_for_inbound_resolver_endpoint": True}])):
            plan = spend_limit_plan()
            plan_change(plan, address)["after"][name] = value
            with self.subTest(address=address, name=name), self.assertRaisesRegex(ValueError, "missing managed resource"):
                validator.verify_runtime_plan(plan)
        for address, names in validator.SPEND_LIMIT_REMOVALS.items():
            for name in names:
                plan = spend_limit_plan()
                change = plan_change(plan, address)
                change["after"].pop(name)
                change["after_unknown"][name] = True
                with self.subTest(address=address, unknown=name), self.assertRaisesRegex(ValueError, "missing managed resource"):
                    validator.verify_runtime_plan(plan)

    def test_ordinary_plans_cannot_move_import_or_read_managed_resources(self):
        for factory, setup in ((existing_setup_plan, False), (existing_setup_plan, True), (setup_plan, True)):
            for address in ("aws_lambda_function.deploy", "aws_s3_bucket.artifacts"):
                for defect in ("move", "import", "read"):
                    if factory is setup_plan and defect == "read":
                        continue
                    plan = factory()
                    resource = next(item for item in plan["resource_changes"] if item["address"] == address)
                    if defect == "move":
                        resource["previous_address"] = "aws_s3_bucket.other"
                    elif defect == "import":
                        resource["change"]["importing"] = {"id": "fixture"}
                    else:
                        resource["change"]["actions"] = ["read"]
                    with (self.subTest(factory=factory.__name__, setup=setup, address=address, defect=defect),
                          self.assertRaisesRegex(ValueError, "not move or adopt")):
                        validator.verify_runtime_plan(plan, setup=setup)

    def test_plans_contain_only_the_known_managed_inventory(self):
        for factory, setup in ((existing_setup_plan, False), (existing_setup_plan, True), (setup_plan, True)):
            for address in ("aws_iam_user.extra", "aws_s3_bucket_ownership_controls.backups", "aws_secretsmanager_secret_policy.extra"):
                for location in ("changes", "planned", "prior", "drift"):
                    if factory is setup_plan and location in ("prior", "drift"):
                        continue
                    plan = factory()
                    resource = {"address": address, "mode": "managed"}
                    if location == "changes":
                        plan["resource_changes"].append(resource | {"change": {"actions": ["create"], "before": None, "after": {}}})
                    elif location == "drift":
                        plan["resource_drift"] = [resource | {"change": {"actions": ["update"]}}]
                    else:
                        values = plan["planned_values"] if location == "planned" else plan["prior_state"]["values"]
                        values["root_module"]["resources"].append(resource | {"values": {}})
                    with (self.subTest(factory=factory.__name__, setup=setup, address=address, location=location),
                          self.assertRaisesRegex(ValueError, "outside the persistent and runtime resource inventory")):
                        validator.verify_runtime_plan(plan, setup=setup)

    def test_ordinary_plans_keep_the_protection_of_persistent_resources(self):
        secret = 'aws_secretsmanager_secret.deployment["server-credentials"]'

        def change_field(address, field, before, after):
            plan = existing_setup_plan()
            for values, value in ((plan["prior_state"]["values"], before), (plan["planned_values"], after)):
                next(resource["values"] for resource in values["root_module"]["resources"]
                     if resource["address"] == address)[field] = value
            change = plan_change(plan, address)
            change.update(actions=["update"], before=change["before"] | {field: before}, after=change["after"] | {field: after})
            return plan

        fields = [("aws_s3_bucket_public_access_block.artifacts", "skip_destroy", None, True),
                   ("aws_s3_bucket_server_side_encryption_configuration.backups", "expected_bucket_owner", "", ACCOUNT),
                   ("aws_s3_bucket.artifacts", "force_destroy", False, True), ("aws_s3_bucket.backups", "force_destroy", False, True),
                   ("aws_s3_bucket_versioning.backups", "mfa", None, "changed"),
                   ("aws_s3_bucket_policy.artifacts", "id", "before", "after"),
                   (secret, "policy", "", "{}"), (secret, "kms_key_id", "", "alias/other"), (secret, "replica", [], ["us-east-1"]),
                   ("aws_secretsmanager_secret.inference_provider_key", "policy", "", "{}")]
        for address, field, before, after in fields:
            for setup in (False, True):
                with (self.subTest(address=address, field=field, setup=setup),
                      self.assertRaisesRegex(ValueError, "cannot change the protection of")):
                    validator.verify_runtime_plan(change_field(address, field, before, after), setup=setup)
        # The protection stays pinned when only the change entry, its unknown values or a recreation shows the difference.
        block = "aws_s3_bucket_public_access_block.artifacts"
        for defect in ({"actions": ["create"], "before": None}, {"after": {}},
                       {"after_unknown": {"block_public_policy": True}}):
            plan = existing_setup_plan()
            plan_change(plan, block).update(defect)
            with self.subTest(defect=defect), self.assertRaisesRegex(ValueError, "cannot change the protection of"):
                validator.verify_runtime_plan(plan)
        for factory in (existing_setup_plan, refresh_plan):
            plan = factory()
            plan["resource_drift"] = [{"address": secret, "mode": "managed", "change": {
                "actions": ["update"], "before": {"policy": ""}, "after": {"policy": "{}"}}}]
            with self.subTest(factory=factory.__name__), self.assertRaises(ValueError):
                validator.verify_runtime_plan(plan)
        document = {"Version": "2012-10-17", "Statement": []}
        plan = existing_setup_plan()
        resource_values(plan, "aws_s3_bucket_policy.artifacts")["policy"] = json.dumps(document)
        resource_values(plan, "data.aws_iam_policy_document.artifacts")["json"] = json.dumps(document)
        with self.assertRaisesRegex(ValueError, "artifacts policy does not contain the exact reopened access"):
            validator.verify_runtime_plan(plan)

        # Tags, a secret's deletion window and a secret added by a new release remain ordinary changes.
        for address, field, before, after in (("aws_s3_bucket.backups", "tags_all", {}, {"purpose": "changed"}),
                                              (secret, "tags", {}, {"purpose": "changed"}), (secret, "recovery_window_in_days", 0, 7)):
            with self.subTest(address=address, field=field):
                validator.verify_runtime_plan(change_field(address, field, before, after), setup=True)
        plan = existing_setup_plan()
        prior = plan["prior_state"]["values"]["root_module"]["resources"]
        prior[:] = [resource for resource in prior if resource["address"] != secret]
        plan_change(plan, secret).update(actions=["create"], before=None, after_unknown={"arn": True})
        validator.verify_runtime_plan(plan, setup=True)

    def test_every_plan_requires_the_expected_bucket_protection(self):
        encryption = "aws_s3_bucket_server_side_encryption_configuration"
        default = "apply_server_side_encryption_by_default"
        weak = [("aws_s3_bucket_public_access_block", {flag: value}) for flag in sorted(validator.PUBLIC_ACCESS_FLAGS) for value in (False, None)]
        weak += [("aws_s3_bucket_public_access_block", {"bucket": "other"}), (encryption, {"bucket": "other"})]
        weak += [(encryption, {"rule": rule}) for rule in (
            None, [], [{}], [{default: []}], [{default: [{"sse_algorithm": "aws:kms"}]}],
            [{default: [{"sse_algorithm": "AES256", "kms_master_key_id": "alias/other"}]}], [{default: [{"sse_algorithm": "AES256"}]}] * 2)]
        for factory in (setup_plan, existing_setup_plan, refresh_plan, initial_fence_plan, restoration_plan, removal_plan):
            validator.verify_runtime_plan(factory())
            for name in ("artifacts", "backups"):
                for kind, values in weak:
                    # The applied state and the configuration agree on the weak value.
                    plan = factory()
                    sections = [plan["planned_values"]] + ([plan["prior_state"]["values"]] if "prior_state" in plan else [])
                    entries = [resource["values"] for section in sections for resource in section["root_module"].get("resources", [])
                               if resource["address"] == f"{kind}.{name}"]
                    entries += [resource["change"][side] for resource in plan.get("resource_changes", []) for side in ("before", "after")
                                if resource["address"] == f"{kind}.{name}" and resource["change"].get(side)]
                    for entry in entries:
                        entry.update(values)
                    with (self.subTest(factory=factory.__name__, name=name, values=values),
                          self.assertRaisesRegex(ValueError, "must block all public access|expected default encryption")):
                        validator.verify_runtime_plan(plan)
            for status in ("Suspended", "Disabled"):
                plan = factory()
                for resources in (section["root_module"]["resources"] for section in (
                        plan["planned_values"], plan.get("prior_state", plan).get("values", plan["planned_values"])) if section["root_module"]):
                    next(resource["values"] for resource in resources if resource["address"] == validator.BACKUP_VERSIONING)[
                        "versioning_configuration"] = [{"status": status}]
                with self.subTest(factory=factory.__name__, status=status), self.assertRaisesRegex(ValueError, "must retain versioning"):
                    validator.verify_runtime_plan(plan)

    def replace_applied(self, address, **earlier):
        """Plan an update from other applied values to the expected ones."""
        plan = existing_setup_plan()
        previous = copy.deepcopy(resource_values(plan, address)) | earlier
        next(resource for resource in plan["prior_state"]["values"]["root_module"]["resources"]
             if resource["address"] == address)["values"] = previous
        plan_change(plan, address).update(actions=["update"], before=previous)
        return plan

    def test_ordinary_plans_repair_drift_to_the_expected_bucket_protection(self):
        kms = [{"apply_server_side_encryption_by_default": [{"sse_algorithm": "aws:kms", "kms_master_key_id": "alias/other"}]}]
        for name in ("artifacts", "backups"):
            for address, earlier, inline in (
                    (f"aws_s3_bucket_public_access_block.{name}", {"block_public_policy": False}, None),
                    (f"aws_s3_bucket_server_side_encryption_configuration.{name}", {"rule": kms}, "server_side_encryption_configuration"),
                    (f"aws_s3_bucket_policy.{name}", {"policy": "{}"}, "policy")):
                plan = self.replace_applied(address, **earlier)
                values = resource_values(plan, address)
                plan["resource_drift"] = [{"address": address, "mode": "managed", "change": {
                    "actions": ["update"], "before": values, "after": values | earlier}}]
                if inline:
                    plan["resource_drift"].append({"address": f"aws_s3_bucket.{name}", "mode": "managed", "change": {
                        "actions": ["update"], "before": {"id": name, inline: "old"}, "after": {"id": name, inline: "new"}}})
                for setup in (False, True):
                    with self.subTest(address=address, setup=setup):
                        validator.verify_runtime_plan(plan, setup=setup)
                # Another attribute that changed outside the plan is not repaired with it.
                plan["resource_drift"][0]["change"]["after"] = values | earlier | {"bucket": "other"}
                with self.subTest(address=address), self.assertRaisesRegex(ValueError, "cannot change the protection of"):
                    validator.verify_runtime_plan(plan)

    def test_ordinary_plans_refuse_other_drift_of_persistent_resources(self):
        for factory in (existing_setup_plan, refresh_plan):
            for address in sorted(validator.PERSISTENT_INSTANCES):
                plan = factory()
                plan["resource_drift"] = [{"address": address, "mode": "managed", "change": {
                    "actions": ["update"], "before": {"id": address, "owner": "a"}, "after": {"id": address, "owner": "b"}}}]
                with self.subTest(factory=factory.__name__, address=address), self.assertRaises(ValueError):
                    validator.verify_runtime_plan(plan)
        for field in ("versioning", "lifecycle_rule", "grant"):
            plan = existing_setup_plan()
            plan["resource_drift"] = [{"address": "aws_s3_bucket.artifacts", "mode": "managed", "change": {
                "actions": ["update"], "before": {field: []}, "after": {field: ["changed"]}}}]
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, "cannot change the protection of"):
                validator.verify_runtime_plan(plan)

    def test_bucket_readback_of_other_resources_is_not_drift(self):
        # The first plan after a creation or a changed bucket policy reads these settings back.
        for factory in (existing_setup_plan, refresh_plan, initial_fence_plan, restoration_plan, removal_plan):
            plan = factory()
            plan["resource_drift"] = [{"address": address, "mode": "managed", "change": {
                "actions": ["update"], "before": {"id": address} | dict.fromkeys(fields, []),
                "after": {"id": address} | dict.fromkeys(fields, ["readback"])}} for address, fields in validator.BUCKET_READBACK.items()]
            with self.subTest(factory=factory.__name__):
                validator.verify_runtime_plan(plan)
            for index in range(2):
                for change in ({"actions": ["delete"]}, {"after": None}, {"after": {"id": "other"}}):
                    defect = copy.deepcopy(plan)
                    defect["resource_drift"][index]["change"].update(change)
                    with self.subTest(factory=factory.__name__, index=index, change=change), self.assertRaises(ValueError):
                        validator.verify_runtime_plan(defect)

    def test_ordinary_plans_apply_only_the_expected_bucket_policy(self):
        for name in ("artifacts", "backups"):
            address = f"aws_s3_bucket_policy.{name}"
            # An earlier release expected fewer statements or roles.
            expected = json.loads(resource_values(existing_setup_plan(), address)["policy"])
            earlier = copy.deepcopy(expected)
            if name == "backups":
                earlier["Statement"][0]["Condition"]["ArnNotEquals"]["aws:PrincipalArn"].pop()
            else:
                earlier["Statement"].pop()
            validator.verify_runtime_plan(self.replace_applied(address, policy=json.dumps(earlier)), setup=True)

            other = copy.deepcopy(expected)
            other["Statement"][0]["Condition"]["ArnNotEquals"]["aws:PrincipalArn"] = [
                PROVISIONING, f"arn:aws:iam::{ACCOUNT}:role/trove-dev-other"]
            text = json.dumps(expected)
            for document in (json.dumps(other), json.dumps(expected | {"Id": "extra"}), json.dumps(earlier),
                             text.replace('"Version"', '"Version": "2008-10-17", "Version"', 1)):
                plan = self.replace_applied(address, policy=json.dumps(earlier))
                resource_values(plan, address)["policy"] = document
                resource_values(plan, f"data.aws_iam_policy_document.{name}")["json"] = document
                with (self.subTest(name=name, document=document),
                      self.assertRaisesRegex(ValueError, "exact reopened access|missing or unknown")):
                    validator.verify_runtime_plan(plan, setup=True)
            for change in ({"actions": ["delete", "create"]}, {"after": {"policy": text}}, {"after_unknown": {"policy": True}},
                           {"after_unknown": {"bucket": True}}, {"actions": ["no-op"]}):
                plan = self.replace_applied(address, policy=json.dumps(earlier))
                plan_change(plan, address).update(change)
                with self.subTest(name=name, change=change), self.assertRaises(ValueError):
                    validator.verify_runtime_plan(plan, setup=True)

    def test_malformed_plans_are_rejected_without_a_traceback(self):
        for error in (IndexError("private"), StopIteration("private"), KeyError("private")):
            with (self.subTest(error=type(error).__name__), patch.object(sys, "argv", ["verify"]),
                  patch.object(sys, "stdin", io.StringIO("{}")), patch.object(validator, "verify_runtime_plan", side_effect=error),
                  patch.object(sys, "stderr", io.StringIO()) as stderr):
                self.assertEqual(validator.main(), 1)
                self.assertEqual(stderr.getvalue(), "AWS infrastructure plan rejected: The AWS plan is missing required validation evidence.\n")

    def test_missing_lifecycle_flags_require_genuinely_new_environment(self):
        for flags in ((None, None), (True, None), (None, False)):
            plan = existing_setup_plan()
            for name, value in zip(("runtime_enabled", "runtime_access_fenced"), flags):
                plan["output_changes"][name]["before"] = value
            with self.subTest(flags=flags), self.assertRaisesRegex(ValueError, "legacy reconciliation"):
                validator.verify_runtime_plan(plan, setup=True)
        plan = setup_plan()
        plan["output_changes"]["recovery_policy"]["before"] = POLICY
        plan["output_changes"]["archive_generation"]["before"] = GENERATION
        with self.assertRaisesRegex(ValueError, "legacy reconciliation"):
            validator.verify_runtime_plan(plan, setup=True)
        plan = setup_plan()
        plan["resource_changes"][0]["change"]["actions"] = ["update"]
        with self.assertRaisesRegex(ValueError, "legacy reconciliation"):
            validator.verify_runtime_plan(plan, setup=True)

    def test_removal_requires_applied_fence_and_absent_ingress(self):
        for name, previous in (("runtime_access_fenced", False), ("runtime_access_fenced", None), ("runtime_enabled", None)):
            plan = removal_plan()
            plan["output_changes"][name]["before"] = previous
            with self.subTest(name=name, previous=previous), self.assertRaisesRegex(ValueError, "previously applied"):
                validator.verify_runtime_plan(plan)
        for address in validator.FENCED_ACCESS:
            resource = {"address": address, "mode": "managed", "values": {"id": "fixture"}}
            for location in ("prior", "planned", "changes", "drift"):
                plan = removal_plan()
                if location == "prior":
                    plan["prior_state"]["values"]["root_module"]["resources"].append(resource)
                elif location == "planned":
                    plan["planned_values"]["root_module"]["resources"].append(resource)
                elif location == "changes":
                    plan["resource_changes"].append(resource | {"change": {"actions": ["delete"]}})
                else:
                    plan["resource_drift"] = [resource | {"change": {"actions": ["delete"]}}]
                with self.subTest(address=address, location=location), self.assertRaisesRegex(ValueError, "must already be absent"):
                    validator.verify_runtime_plan(plan)

    def test_matching_documents_must_contain_exact_denies(self):
        for name in validator.PERSISTENT_BUCKETS:
            for defect in ("empty", "allow", "extra_principal", "wrong_resource", "missing_tls", "wrong_account", "wrong_action"):
                plan = removal_plan()
                bucket = resource_values(plan, f"aws_s3_bucket.{name}")["id"]
                document = fenced_policy(name, bucket)
                statements = document["Statement"]
                if defect == "empty":
                    statements.clear()
                elif defect == "allow":
                    statements[0]["Effect"] = "Allow"
                elif defect == "extra_principal":
                    statements[0]["Condition"]["ArnNotEquals"]["aws:PrincipalArn"] = [PROVISIONING, "arn:aws:iam::111122223333:role/unrelated"]
                elif defect == "wrong_resource":
                    statements[0]["Resource"] = "*"
                elif defect == "missing_tls":
                    statements.pop()
                elif defect == "wrong_account":
                    statements[0]["Condition"]["ArnNotEquals"]["aws:PrincipalArn"] = PROVISIONING.replace(ACCOUNT, "222233334444")
                else:
                    statements[0]["Action"] = ["s3:GetObject"]
                policy = json.dumps(document)
                resource_values(plan, f"aws_s3_bucket_policy.{name}")["policy"] = policy
                resource_values(plan, f"data.aws_iam_policy_document.{name}")["json"] = policy
                resource_values(plan, f'data.aws_s3_bucket_policy.runtime_fence["{name}"]')["policy"] = policy
                prior_policy = next(resource for resource in plan["prior_state"]["values"]["root_module"]["resources"]
                                    if resource["address"] == f"aws_s3_bucket_policy.{name}")
                prior_policy["values"]["policy"] = policy
                with self.subTest(bucket=name, defect=defect), self.assertRaisesRegex(ValueError, "exact provisioning-only"):
                    validator.verify_runtime_plan(plan)

    def test_runtime_deletion_is_limited_to_the_exact_inventory(self):
        for address in ("aws_s3_bucket.unexpected", 'aws_secretsmanager_secret.deployment["unexpected"]',
                        "aws_subnet.public[2]", 'aws_iam_role.workload["unexpected"]'):
            plan = removal_plan()
            plan["resource_changes"][-1]["address"] = address
            with self.subTest(address=address), self.assertRaisesRegex(ValueError, "protected or unknown"):
                validator.verify_runtime_plan(plan)
        plan = removal_plan()
        plan["resource_changes"].pop()
        with self.assertRaisesRegex(ValueError, "account for every existing"):
            validator.verify_runtime_plan(plan)
        plan = removal_plan()
        plan["prior_state"]["values"]["root_module"]["resources"].append({"address": "aws_s3_bucket.unexpected", "mode": "managed", "values": {}})
        with self.assertRaisesRegex(ValueError, "outside the persistent and runtime resource inventory"):
            validator.verify_runtime_plan(plan)

    def test_stopped_removal_continues_with_only_the_remaining_runtime(self):
        validator.verify_runtime_plan(stopped_removal_plan())
        for defect, message in (("kept", "account for every existing"), ("updated", "only delete known"),
                                ("recreated", "only delete known"), ("persistent", "protected or unknown"),
                                ("persistent drift", "free of drift"), ("persistent update", "cannot add, remove or change"),
                                ("unknown", "outside the persistent and runtime"), ("planned", "retain exactly")):
            plan = stopped_removal_plan()
            last = plan["resource_changes"][-1]
            if defect == "kept":
                plan["resource_changes"].pop()
            elif defect == "updated":
                last["change"]["actions"] = ["update"]
            elif defect == "recreated":
                last["change"]["actions"] = ["delete", "create"]
            elif defect == "persistent":
                plan_change(plan, "aws_s3_bucket.backups")["actions"] = ["delete"]
            elif defect == "persistent drift":
                plan["resource_drift"] = [{"address": "aws_s3_bucket.artifacts", "mode": "managed", "change": {"actions": ["delete"]}}]
            elif defect == "persistent update":
                plan_change(plan, 'aws_secretsmanager_secret.deployment["server-credentials"]')["actions"] = ["update"]
            elif defect == "unknown":
                plan["prior_state"]["values"]["root_module"]["resources"].append(
                    {"address": "aws_iam_user.extra", "mode": "managed", "values": {}})
            else:
                plan["planned_values"]["root_module"]["resources"].append(
                    {"address": "aws_vpc.this", "mode": "managed", "values": {"id": "aws_vpc.this"}})
            with self.subTest(defect=defect), self.assertRaisesRegex(ValueError, message):
                validator.verify_runtime_plan(plan)

    def test_stopped_removal_deletes_a_remaining_publisher_role(self):
        address = 'aws_iam_role.workload["certificate-publisher"]'
        validator.verify_runtime_plan(add_remaining_publisher(stopped_removal_plan()))
        for defect in ("open store", "recreated role", "kept", "first removal"):
            plan = add_remaining_publisher(stopped_removal_plan())
            if defect == "open store":
                store = next(item for item in plan["prior_state"]["values"]["root_module"]["resources"]
                             if item["address"] == "data.aws_secretsmanager_secret.certificate[0]")
                store["values"]["policy"] = json.dumps(validator.retained_policy(store["values"]["arn"], "dev", "AROA" + "1" * 17))
            elif defect == "recreated role":
                plan["resource_drift"] = [{"address": address, "mode": "managed", "change": {"actions": ["update"]}}]
            elif defect == "kept":
                plan["resource_changes"].pop()
            else:
                plan["output_changes"]["runtime_enabled"]["before"] = True
            with self.subTest(defect=defect), self.assertRaisesRegex(ValueError, "fence"):
                validator.verify_runtime_plan(plan)

    def test_fenced_restoration_preserves_exact_inventory(self):
        validator.verify_runtime_plan(restoration_plan())
        for defect in ("missing", "unexpected", "change", "changed-values", "move", "drift"):
            plan = restoration_plan()
            resources = plan["planned_values"]["root_module"]["resources"]
            change = plan["resource_changes"][0]
            if defect == "missing":
                resources.pop(0)
            elif defect == "unexpected":
                resources.append({"address": 'aws_secretsmanager_secret.deployment["unexpected"]', "mode": "managed", "values": {}})
            elif defect == "change":
                change["change"]["actions"] = ["update"]
            elif defect == "changed-values":
                resources[0]["values"] = {"id": "different"}
            elif defect == "move":
                change["previous_address"] = "aws_s3_bucket.other"
            else:
                plan["resource_drift"] = [{"address": change["address"], "mode": "managed"}]
            with self.subTest(defect=defect), self.assertRaises(ValueError):
                validator.verify_runtime_plan(plan)

    def test_setup_and_refresh_cannot_publish_changed_lifecycle_flags(self):
        validator.verify_runtime_plan(refresh_plan(), setup=True)
        validator.verify_runtime_plan(refresh_plan())
        for plan in (setup_plan(), refresh_plan()):
            set_flag(plan, "runtime_enabled", True, True)
            set_flag(plan, "runtime_access_fenced", False, True)
            with self.assertRaises(ValueError):
                validator.verify_runtime_plan(plan, setup=True)
        for name in ("runtime_enabled", "runtime_access_fenced"):
            for setup in (True, False):
                plan = refresh_plan()
                after = plan["output_changes"][name]["after"]
                set_flag(plan, name, after, not after)
                with self.subTest(name=name, setup=setup), self.assertRaisesRegex(ValueError, "refresh-only plan cannot change"):
                    validator.verify_runtime_plan(plan, setup=setup)
        plan = refresh_plan()
        plan["resource_drift"] = [{"address": "aws_s3_bucket.backups", "mode": "managed", "change": {"actions": ["delete"]}}]
        with self.assertRaisesRegex(ValueError, "free of drift"):
            validator.verify_runtime_plan(plan, setup=True)

    def test_restoration_requires_complete_inventory_for_access_mode(self):
        for api_access in ("development", "production"):
            plan = restoration_plan(api_access)
            validator.verify_runtime_plan(plan)
            for address in ("aws_eks_cluster.this", "aws_vpc.this", 'aws_iam_role.workload["server"]'):
                incomplete = copy.deepcopy(plan)
                resources = incomplete["planned_values"]["root_module"]["resources"]
                resources[:] = [resource for resource in resources if resource["address"] != address]
                with self.subTest(api_access=api_access, address=address), self.assertRaisesRegex(ValueError, "complete expected runtime"):
                    validator.verify_runtime_plan(incomplete)
        plan = restoration_plan("development")
        plan["variables"]["api_access"]["value"] = "production"
        with self.assertRaisesRegex(ValueError, "complete expected runtime"):
            validator.verify_runtime_plan(plan)

    def test_reopening_allows_only_exact_access_and_bucket_policy_changes(self):
        with self.assertRaisesRegex(ValueError, "requires the saved-plan operator"):
            validator.verify_runtime_plan(reopening_plan())
        validator.verify_runtime_plan(reopening_plan(), operator=True)
        for address in ("aws_s3_bucket_lifecycle_configuration.backups", "aws_secretsmanager_secret.inference_provider_key", "aws_eks_cluster.this"):
            plan = reopening_plan()
            change = next(resource["change"] for resource in plan["resource_changes"] if resource["address"] == address)
            change["actions"] = ["update"]
            with self.subTest(address=address), self.assertRaises(ValueError):
                validator.verify_runtime_plan(plan, operator=True)
        for name in ("artifacts", "backups"):
            for defect in ("empty", "broader", "wrong_prior", "replace", "missing"):
                plan = reopening_plan()
                address = f"aws_s3_bucket_policy.{name}"
                change = next(resource["change"] for resource in plan["resource_changes"] if resource["address"] == address)
                if defect == "empty" or defect == "broader":
                    values = resource_values(plan, address)
                    policy = json.loads(values["policy"])
                    if defect == "empty":
                        policy["Statement"] = []
                    else:
                        policy["Statement"][0]["Action"] = "s3:*"
                    values["policy"] = json.dumps(policy)
                    resource_values(plan, f"data.aws_iam_policy_document.{name}")["json"] = values["policy"]
                elif defect == "wrong_prior":
                    change["before"]["policy"] = "{}"
                elif defect == "replace":
                    change["actions"] = ["delete", "create"]
                else:
                    resources = plan["planned_values"]["root_module"]["resources"]
                    resources[:] = [resource for resource in resources if resource["address"] != address]
                with self.subTest(bucket=name, defect=defect), self.assertRaises(ValueError):
                    validator.verify_runtime_plan(plan, operator=True)
        for address, attribute, value in (("aws_route53_record.hostname", "records", ["192.0.2.3"]),
                                          ("aws_route53_record.hostname", "name", "wrong.example.org"),
                                          ("aws_eks_access_entry.deploy_function", "kubernetes_groups", ["system:masters"]),
                                          ("aws_eks_access_entry.deploy_function", "principal_arn", PROVISIONING)):
            plan = reopening_plan()
            resource_values(plan, address)[attribute] = value
            with self.subTest(address=address, attribute=attribute), self.assertRaisesRegex(ValueError, "Reopening may only restore"):
                validator.verify_runtime_plan(plan, operator=True)
        plan = reopening_plan()
        plan["resource_changes"] = [resource for resource in plan["resource_changes"] if resource["address"] != "aws_route53_record.hostname"]
        with self.assertRaisesRegex(ValueError, "both intended access resources"):
            validator.verify_runtime_plan(plan, operator=True)

    def test_open_runtime_and_initial_fence_reject_destructive_runtime_changes(self):
        for actions in (["delete"], ["delete", "create"], ["create", "delete"], ["forget"]):
            plan = existing_setup_plan()
            next(resource for resource in plan["resource_changes"] if resource["address"] == "aws_eks_cluster.this")["change"]["actions"] = actions
            with self.subTest(actions=actions), self.assertRaisesRegex(ValueError, "verified runtime-removal plan"):
                validator.verify_runtime_plan(plan)
        validator.verify_runtime_plan(initial_fence_plan())
        for address, actions in (("aws_eks_cluster.this", ["delete", "create"]),
                                 ("aws_iam_role.node", ["update"]),
                                 ("aws_s3_bucket_policy.artifacts", ["delete", "create"]),
                                 ("aws_route53_record.hostname", ["no-op"])):
            plan = initial_fence_plan()
            next(resource for resource in plan["resource_changes"] if resource["address"] == address)["change"]["actions"] = actions
            with self.subTest(address=address, actions=actions), self.assertRaises(ValueError):
                validator.verify_runtime_plan(plan)

    def test_recovery_policy_changes_require_separate_open_policy_plan(self):
        def change_policy(plan):
            set_policy(plan, {"mode": "disposable", "window_days": None})

        for factory in (refresh_plan, removal_plan, restoration_plan, initial_fence_plan, reopening_plan):
            plan = factory()
            change_policy(plan)
            for policy_change in (False, True):
                with self.subTest(factory=factory.__name__, policy_change=policy_change), self.assertRaises(ValueError):
                    validator.verify_runtime_plan(plan, policy_change=policy_change)
        plan = reopening_plan()
        set_flag(plan, "runtime_access_fenced", False, False)
        for resource in plan["resource_changes"]:
            change = resource["change"]
            change.update(actions=["no-op"], before=change["after"])
        plan["prior_state"]["values"] = copy.deepcopy(plan["planned_values"])
        change_policy(plan)
        with self.assertRaisesRegex(ValueError, "separate policy-change plan"):
            validator.verify_runtime_plan(plan, setup=True)
        with self.assertRaisesRegex(ValueError, "explicit matching desired policy"):
            validator.verify_runtime_plan(plan, policy_change=True)
        with self.assertRaisesRegex(ValueError, "explicit matching desired policy"):
            validator.verify_runtime_plan(plan, policy_change=True, desired_policy=POLICY)
        validator.verify_runtime_plan(plan, policy_change=True, desired_policy=DESIRED_POLICY)
        validator.verify_runtime_plan(plan, policy_change=True, desired_policy={"mode": "disposable"})
        for desired in ({"mode": "disposable", "unexpected": None}, {"mode": "disposable", "window_days": 1},
                        {"mode": "bounded"}, {}):
            with self.subTest(desired=desired), self.assertRaisesRegex(ValueError, "explicit matching desired policy"):
                validator.verify_runtime_plan(plan, policy_change=True, desired_policy=desired)
        # The switch deletes no backup copy or key and changes no retention or deletion window.
        for address, actions in (("aws_eks_cluster.this", ["update"]),
                                 ("aws_s3_bucket.backups", ["delete"]),
                                 ("aws_s3_bucket_versioning.backups", ["update"]),
                                 ("aws_s3_bucket_lifecycle_configuration.backups", ["update"]),
                                 ("aws_s3_bucket_policy.backups", ["update"]),
                                 ('aws_secretsmanager_secret.deployment["source-identity-keyring"]', ["update"]),
                                 ('aws_secretsmanager_secret.deployment["source-identity-keyring"]', ["delete"])):
            changed = copy.deepcopy(plan)
            plan_change(changed, address)["actions"] = actions
            with self.subTest(address=address, actions=actions), self.assertRaisesRegex(ValueError, "reviewed separately"):
                validator.verify_runtime_plan(changed, policy_change=True, desired_policy=DESIRED_POLICY)

    def test_certificate_publisher_inventory_matches_persistent_store_setup(self):
        plan = add_certificate_publisher_creation(restoration_plan())
        arn = plan["variables"]["certificate_secret_arn"]["value"]
        generation = plan["variables"]["certificate_publisher_generation"]["value"]
        without_publisher = copy.deepcopy(plan)
        without_publisher["planned_values"]["root_module"]["resources"] = [
            resource for resource in without_publisher["planned_values"]["root_module"]["resources"]
            if resource["address"] not in validator.CERTIFICATE_RUNTIME]
        with self.assertRaisesRegex(ValueError, "complete expected runtime"):
            validator.verify_runtime_plan(without_publisher)
        validator.verify_runtime_plan(plan)
        # Even a recreation on a different cluster cannot reuse the active generation.
        store = resource_values(plan, "data.aws_secretsmanager_secret.certificate[0]")
        closed_policy = store["policy"]
        store["policy"] = "{}"
        with self.assertRaisesRegex(ValueError, "provisioning-only certificate fence"):
            validator.verify_runtime_plan(plan)
        store["policy"] = closed_policy
        store["tags"]["ActiveGeneration"] = generation
        with self.assertRaisesRegex(ValueError, "cannot reuse"):
            validator.verify_runtime_plan(plan)
        del store["tags"]["ActiveGeneration"]
        policy = resource_values(plan, 'aws_iam_role_policy.workload["certificate-publisher"]')
        valid_policy = policy["policy"]
        policy["policy"] = "{}"
        with self.assertRaisesRegex(ValueError, "exact generation and store"):
            validator.verify_runtime_plan(plan)
        policy["policy"] = valid_policy
        plan["variables"]["certificate_secret_arn"]["value"] = None
        with self.assertRaisesRegex(ValueError, "exact environment certificate store ARN"):
            validator.verify_runtime_plan(plan)
        plan["variables"].pop("certificate_secret_arn")
        plan["variables"].pop("certificate_publisher_generation")
        with self.assertRaisesRegex(ValueError, "must be absent"):
            validator.verify_runtime_plan(plan)
        rehearsal = json.loads(json.dumps(restoration_plan()).replace("trove-dev-", "trove-tlsrehearsal-"))
        rehearsal["variables"]["environment"]["value"] = "tlsrehearsal"
        rehearsal["variables"]["certificate_secret_arn"] = {"value": None}
        validator.verify_runtime_plan(rehearsal)
        # Rehearsal also excludes the publisher roles, even with a malformed certificate input.
        plan["variables"]["environment"]["value"] = "tlsrehearsal"
        plan["variables"]["certificate_secret_arn"] = {"value": arn}
        with self.assertRaisesRegex(ValueError, "must be absent"):
            validator.verify_runtime_plan(plan)

    def test_existing_publisher_plan_keeps_exact_role_identity_and_trust(self):
        generation = "fixture-generation"
        hostname = RUNTIME_OUTPUTS["hostname"]
        arn = f"arn:aws:secretsmanager:{REGION}:{ACCOUNT}:secret:tls-certificate-AbCd12"
        issuer = f"oidc.eks.{REGION}.amazonaws.com/id/EXAMPLE"
        role = validator.publisher_role_name("dev", generation, issuer)
        role_id = "AROA" + "1" * 17
        role_arn = f"arn:aws:iam::{ACCOUNT}:role/{role}"
        role_address = 'aws_iam_role.workload["certificate-publisher"]'
        policy_address = 'aws_iam_role_policy.workload["certificate-publisher"]'
        data_address = "data.aws_secretsmanager_secret.certificate[0]"
        planned = {
            role_address: {"mode": "managed", "values": {
                "name": role, "arn": role_arn, "unique_id": role_id,
                "assume_role_policy": json.dumps(validator.publisher_trust(ACCOUNT, issuer)),
                "permissions_boundary": f"arn:aws:iam::{ACCOUNT}:policy/trove-dev-boundary",
            }},
            policy_address: {"mode": "managed", "values": {
                "name": "certificate-publisher", "role": role,
                "policy": json.dumps(validator.publisher_policy(arn, "dev", hostname, generation)),
            }},
            data_address: {"mode": "data", "values": {
                "arn": arn, "tags": {"ActiveGeneration": generation},
                "policy": json.dumps(validator.retained_policy(arn, "dev", role_id)),
            }},
            "aws_eks_cluster.this": {"mode": "managed", "values": {
                "identity": [{"oidc": [{"issuer": "https://" + issuer}]}],
            }},
        }
        plan = {
            "variables": {name: {"value": value} for name, value in {
                "environment": "dev", "region": REGION, "certificate_publisher_generation": generation,
                "certificate_secret_arn": arn,
            }.items()},
            "planned_values": {"outputs": {name: {"value": value} for name, value in {
                "hostname": hostname, "certificate_publisher_generation": generation,
                "certificate_publisher_role_id": role_id, "certificate_publisher_role_arn": role_arn,
            }.items()}},
        }
        plan["output_changes"] = {"certificate_publisher_role_id": {"before": role_id, "after": role_id, "after_unknown": False}}
        prior = copy.deepcopy(planned)
        changes = {role_address: {"actions": ["no-op"]}}
        validator.verify_certificate_publisher_plan(plan, planned, prior, changes, enabled=True)
        with patch.dict(changes[role_address], {"actions": ["delete", "create"]}):
            with self.assertRaisesRegex(ValueError, "separate fenced reconciliation"):
                validator.verify_certificate_publisher_plan(plan, planned, prior, changes, enabled=True)
        with patch.dict(planned[data_address]["values"], {"policy": json.dumps(
                validator.retained_policy(arn, "dev", "AROA" + "2" * 17))}):
            with self.assertRaisesRegex(ValueError, "does not match"):
                validator.verify_certificate_publisher_plan(plan, planned, prior, changes, enabled=True)
        with patch.dict(planned[policy_address]["values"], {"role": "wrong-role"}):
            with self.assertRaisesRegex(ValueError, "does not match"):
                validator.verify_certificate_publisher_plan(plan, planned, prior, changes, enabled=True)

        # A refresh can discover a same-name recreated role and put its new ID
        # into both plan snapshots and the planned output, including with a closed store.
        new_role_id = "AROA" + "2" * 17
        planned[role_address]["values"]["unique_id"] = new_role_id
        prior[role_address]["values"]["unique_id"] = new_role_id
        plan["planned_values"]["outputs"]["certificate_publisher_role_id"]["value"] = new_role_id
        plan["output_changes"]["certificate_publisher_role_id"]["after"] = new_role_id
        planned[data_address]["values"]["policy"] = json.dumps(validator.retained_policy(arn, "dev"))
        for resource_changes in (changes, {}):
            with self.subTest(refresh_only=not resource_changes), self.assertRaisesRegex(ValueError, "separate fenced reconciliation"):
                validator.verify_certificate_publisher_plan(plan, planned, prior, resource_changes, enabled=True)
        for applied in (None, "", new_role_id):
            with self.subTest(applied=applied):
                plan["output_changes"]["certificate_publisher_role_id"]["before"] = applied
                if applied == new_role_id:
                    validator.verify_certificate_publisher_plan(plan, planned, prior, changes, enabled=True)
                else:
                    with self.assertRaisesRegex(ValueError, "separate fenced reconciliation"):
                        validator.verify_certificate_publisher_plan(plan, planned, prior, changes, enabled=True)

    def test_new_publisher_cannot_replace_a_previously_applied_identity_missing_from_refresh(self):
        plan = add_certificate_publisher_creation(restoration_plan())
        plan["output_changes"]["certificate_publisher_role_id"] = {"before": "AROA" + "1" * 17}
        with self.assertRaisesRegex(ValueError, "separate fenced reconciliation"):
            validator.verify_runtime_plan(plan)

    def test_publisher_removal_requires_exact_previously_applied_role_identity(self):
        plan = add_certificate_publisher_creation(restoration_plan())
        arn = plan["variables"]["certificate_secret_arn"]["value"]
        role_address = 'aws_iam_role.workload["certificate-publisher"]'
        store_address = "data.aws_secretsmanager_secret.certificate[0]"
        role_id = "AROA" + "1" * 17
        identity = {"unique_id": role_id}
        planned = {store_address: {"mode": "data", "values": {
            "arn": arn, "tags": {}, "policy": json.dumps(validator.retained_policy(arn, "dev")),
        }}}
        prior = {role_address: {"mode": "managed", "values": dict(identity)}}
        changes = {role_address: {"actions": ["delete"], "before": dict(identity)}}
        plan["output_changes"]["certificate_publisher_role_id"] = {"before": role_id, "after": None}
        plan["output_changes"]["runtime_enabled"]["before"] = True
        validator.verify_certificate_publisher_plan(plan, planned, prior, changes, enabled=False)
        for changed_id in (None, "", "AROA" + "2" * 17):
            with self.subTest(changed_id=changed_id):
                plan["output_changes"]["certificate_publisher_role_id"]["before"] = changed_id
                with self.assertRaisesRegex(ValueError, "separate fenced reconciliation"):
                    validator.verify_certificate_publisher_plan(plan, planned, prior, changes, enabled=False)
        plan["output_changes"]["certificate_publisher_role_id"]["before"] = role_id
        with self.assertRaisesRegex(ValueError, "separate fenced reconciliation"):
            validator.verify_certificate_publisher_plan(plan, planned, {}, {}, enabled=False)
        plan["output_changes"]["certificate_publisher_role_id"]["before"] = None
        validator.verify_certificate_publisher_plan(plan, planned, {}, {}, enabled=False)

    def test_publisher_removal_rechecks_live_identity(self):
        name = "fixture-publisher"
        role_id = "AROA" + "1" * 17
        arn = f"arn:aws:iam::{ACCOUNT}:role/{name}"
        address = 'aws_iam_role.workload["certificate-publisher"]'
        plan = {"prior_state": {"values": {"root_module": {"resources": [{
            "address": address, "mode": "managed", "values": {"name": name, "unique_id": role_id, "arn": arn},
        }]}}}}
        outputs = {"certificate_publisher_role_arn": arn, "certificate_publisher_role_id": role_id}
        identity = {"account": ACCOUNT, "region": REGION}
        live = {"RoleName": name, "RoleId": role_id, "Arn": arn}
        with patch.object(validator, "command_json", return_value={"Role": live}) as read:
            self.assertEqual(validator.publisher_removal_identity(plan, outputs, identity), {"arn": arn, "role_id": role_id})
            self.assertEqual(read.call_count, 1)
        with patch.object(validator, "command_json", return_value={"Role": live | {"RoleId": "AROA" + "2" * 17}}):
            with self.assertRaisesRegex(ValueError, "live certificate publisher differs"):
                validator.publisher_removal_identity(plan, outputs, identity)
        with patch.object(validator, "command_json") as read:
            with self.assertRaisesRegex(ValueError, "applied certificate publisher differs"):
                validator.publisher_removal_identity(plan, outputs | {"certificate_publisher_role_id": None}, identity)
            with self.assertRaisesRegex(ValueError, "applied certificate publisher differs"):
                validator.publisher_removal_identity(plan, outputs | {"runtime_enabled": False}, identity)
            read.assert_not_called()
        # After a removal that stopped, the state identifies the role and the live role must still be the same.
        with patch.object(validator, "command_json", return_value={"Role": live}):
            self.assertEqual(validator.publisher_removal_identity(plan, {"runtime_enabled": False}, identity),
                             {"arn": arn, "role_id": role_id})
        with patch.object(validator, "command_json", return_value={"Role": live | {"RoleId": "AROA" + "2" * 17}}):
            with self.assertRaisesRegex(ValueError, "live certificate publisher differs"):
                validator.publisher_removal_identity(plan, {"runtime_enabled": False}, identity)

    def test_publisher_creation_accepts_a_closed_store_with_a_pinned_previous_generation(self):
        plan = add_certificate_publisher_creation(restoration_plan())
        store = resource_values(plan, "data.aws_secretsmanager_secret.certificate[0]")
        store["tags"]["ActiveGeneration"] = "previous-generation"
        arn = store["arn"]
        binding = {"identity": {"region": REGION}}
        metadata = {"ARN": arn, "Name": "tls-certificate",
                    "Tags": [{"Key": "ActiveGeneration", "Value": "previous-generation"}]}
        policy = {"ARN": arn, "Name": "tls-certificate", "ResourcePolicy": store["policy"]}
        with patch.object(validator, "command_json", side_effect=[metadata, policy]) as read:
            evidence = validator.publisher_creation_evidence(plan, binding, "dev")
            self.assertEqual(evidence["active_generation"], "previous-generation")
            self.assertEqual(evidence["policy_sha256"], validator.digest_json(validator.retained_policy(arn, "dev")))
            self.assertEqual(read.call_count, 2)
        for tags in ([], metadata["Tags"] * 2):
            with self.subTest(tags=tags), patch.object(validator, "command_json", return_value=metadata | {"Tags": tags}):
                with self.assertRaisesRegex(ValueError, "live certificate store generation differs"):
                    validator.publisher_creation_evidence(plan, binding, "dev")

    def test_rebuild_refuses_the_generation_of_the_removed_runtime(self):
        """After the end of the registration, no tag of the store names that generation."""
        plan = add_certificate_publisher_creation(restoration_plan())
        generation = plan["variables"]["certificate_publisher_generation"]["value"]
        self.assertNotIn("ActiveGeneration", resource_values(plan, "data.aws_secretsmanager_secret.certificate[0]")["tags"])
        change = {"before": "former-generation", "after": generation, "after_unknown": False}
        plan["output_changes"]["certificate_publisher_generation"] = change
        validator.verify_runtime_plan(plan)
        change["before"] = generation
        with self.assertRaisesRegex(ValueError, "generation of the removed runtime"):
            validator.verify_runtime_plan(plan)
        # A creation that stopped has already recorded the enabled runtime and its new generation.
        plan["output_changes"]["runtime_enabled"]["before"] = True
        validator.verify_runtime_plan(plan)

    def test_runtime_fence_requires_the_closed_certificate_policy(self):
        arn = f"arn:aws:secretsmanager:{REGION}:{ACCOUNT}:secret:tls-certificate-AbCd12"
        outputs = {"account_id": ACCOUNT, "region": REGION, "runtime_enabled": False,
                   "runtime_access_fenced": True, "certificate_secret_arn": arn} | BUCKET_OUTPUTS
        identity = {"account": ACCOUNT, "region": REGION, "role": PROVISIONING}
        closed = validator.retained_policy(arn, "dev")
        active = validator.retained_policy(arn, "dev", "AROA" + "1" * 17)

        def read(command):
            if "get-resource-policy" in command:
                return {"ARN": arn, "Name": "tls-certificate", "ResourcePolicy": json.dumps(closed)}
            bucket = command[command.index("--bucket") + 1]
            name = next(name for name, output in validator.PERSISTENT_BUCKETS.items() if BUCKET_OUTPUTS[output] == bucket)
            return {"Policy": json.dumps(fenced_policy(name, bucket))}

        with patch.object(validator, "command_json", side_effect=read) as mock:
            evidence = validator.live_fence_evidence(outputs, identity, "dev")
            self.assertEqual(evidence["certificate"]["policy_sha256"], validator.digest_json(closed))
            self.assertEqual(mock.call_count, 3)
        with patch.object(validator, "command_json", return_value={
            "ARN": arn, "Name": "tls-certificate", "ResourcePolicy": json.dumps(active),
        }) as mock:
            with self.assertRaisesRegex(ValueError, "store fence differs"):
                validator.live_fence_evidence(outputs, identity, "dev")
            self.assertEqual(mock.call_count, 1)

    def test_cluster_nested_inventory_and_teardown_authority(self):
        outputs = {"account_id": ACCOUNT, "region": REGION, "runtime_enabled": True,
                   "runtime_access_fenced": True, "cluster_endpoint": "https://fixture.example.org"} | RUNTIME_OUTPUTS | BUCKET_OUTPUTS
        backend = {"bucket": "fixture-state", "key": "aws/terraform.tfstate", "workspace": "default", "region": REGION}
        binding = {"identity": {"account": ACCOUNT, "region": REGION, "role": PROVISIONING},
                   "backend": backend | {"key": "aws-cluster/terraform.tfstate"}}
        state = {"version": 4, "lineage": "fixture", "serial": 1, "outputs": {name: {"value": value} for name, value in outputs.items()},
                 "resources": []}
        remote = {"address": "data.terraform_remote_state.infrastructure", "mode": "data", "values": {
            "backend": "s3", "config": {"bucket": backend["bucket"], "key": backend["key"], "region": REGION}, "outputs": outputs}}
        managed = [{"address": address, "mode": "managed", "values": {"id": address}} for address in sorted(validator.CLUSTER_ROOT_INSTANCES)]
        nested = {"address": validator.INFERENCE_TEAMS, "mode": "managed", "values": {"id": "teams"}}
        child = {"address": "module.inference_provider", "resources": [nested]}
        plan = {"errored": False, "variables": {"region": {"value": REGION}, "state_bucket": {"value": backend["bucket"]},
                "infrastructure_state_key": {"value": backend["key"]}, "inference_provider": {"value": {"model": "fixture"}}},
                "planned_values": {"root_module": {"resources": []}},
                "prior_state": {"values": {"root_module": {"resources": [remote] + managed, "child_modules": [child]}}},
                "resource_changes": [resource | {"change": {"actions": ["delete"], "before": resource["values"], "after": None}}
                                     for resource in managed + [nested]]}

        def verify(candidate, *, teardown=True, cluster_state=None):
            def read(command, *, env=None):
                return cluster_state if command[1] == "-chdir=/fixture/aws-cluster" else state

            with patch.object(validator, "backend_binding", return_value=backend), \
                    patch.object(validator, "command_json", side_effect=read), \
                    patch.object(validator, "live_fence_evidence", return_value={"verified": "fixture"}), \
                    patch.object(validator, "live_backup_evidence", return_value={"verified": "fixture"}):
                return validator.verify_cluster_plan(candidate, Path("/fixture/aws-cluster"), binding, "dev", teardown=teardown)

        verify(plan)
        for defect in ("unknown-root", "unknown-module", "unknown-child", "duplicate-child", "duplicate-root", "duplicate-change",
                       "missing-change", "missing-configured-child", "wrong-before", "managed-drift", "unconfigured"):
            candidate = copy.deepcopy(plan)
            prior = candidate["prior_state"]["values"]["root_module"]
            children = prior["child_modules"]
            changes = candidate["resource_changes"]
            if defect == "unknown-root":
                extra = {"address": "terraform_data.unrelated", "mode": "managed", "values": {"id": "unknown"}}
                prior["resources"].append(extra)
                changes.append(extra | {"change": {"actions": ["delete"], "before": extra["values"], "after": None}})
            elif defect == "unknown-module":
                children.append({"address": "module.unknown", "resources": []})
            elif defect == "unknown-child":
                children[0]["resources"][0]["address"] = "module.inference_provider.terraform_data.teams[1]"
            elif defect == "duplicate-child":
                children[0]["resources"].append(children[0]["resources"][0])
            elif defect == "duplicate-root":
                prior["resources"].append(prior["resources"][-1])
            elif defect == "duplicate-change":
                changes.append(changes[-1])
            elif defect == "missing-change":
                changes.pop()
            elif defect == "missing-configured-child":
                children.clear()
                changes[:] = [change for change in changes if change["address"] != validator.INFERENCE_TEAMS]
            elif defect == "wrong-before":
                changes[-1]["change"]["before"] = {"id": "different"}
            elif defect == "managed-drift":
                candidate["resource_drift"] = [changes[-1]]
            else:
                candidate["variables"]["inference_provider"]["value"] = None
            with self.subTest(defect=defect), self.assertRaises(ValueError):
                verify(candidate)

        interrupted = copy.deepcopy(plan)
        prior = interrupted["prior_state"]["values"]["root_module"]
        prior["resources"] = [resource for resource in prior["resources"]
                              if resource["address"] in (remote["address"], "helm_release.argocd")]
        prior.pop("child_modules")
        interrupted["resource_changes"] = [resource for resource in interrupted["resource_changes"]
                                           if resource["address"] == "helm_release.argocd"]
        helm = {"mode": "managed", "type": "helm_release", "name": "argocd", "instances": [{}]}
        bootstrap_state = {"version": 4, "lineage": "cluster-fixture", "serial": 2, "resources": [helm]}
        evidence = verify(interrupted, cluster_state=bootstrap_state)["interrupted_bootstrap"]
        self.assertEqual(evidence["managed_inventory"], ["helm_release.argocd"])
        self.assertEqual(evidence["state_serial"], 2)
        for resources in ([], [helm, helm | {"type": "terraform_data", "name": "site_values"}],
                          [helm | {"module": "module.unknown"}], [helm | {"instances": [{"deposed": "fixture"}]}],
                          [helm | {"instances": [{"index_key": 0}]}]):
            with self.subTest(resources=resources), self.assertRaisesRegex(ValueError, "exact targeted bootstrap managed state"):
                verify(interrupted, cluster_state=bootstrap_state | {"resources": resources})

        revision = {"mode": "managed", "type": "terraform_data", "name": "initial_revision", "instances": [{}]}
        for inventory, resources in (({"terraform_data.initial_revision"}, [revision]),
                                     ({"helm_release.argocd", "terraform_data.initial_revision"}, [helm, revision])):
            candidate = copy.deepcopy(plan)
            prior = candidate["prior_state"]["values"]["root_module"]
            prior["resources"] = [item for item in prior["resources"] if item["address"] in inventory | {remote["address"]}]
            prior.pop("child_modules")
            candidate["resource_changes"] = [item for item in candidate["resource_changes"] if item["address"] in inventory]
            with self.subTest(inventory=inventory):
                observed = verify(candidate, cluster_state=bootstrap_state | {"resources": resources})["interrupted_bootstrap"]
                self.assertEqual(observed["managed_inventory"], sorted(inventory))
                with self.assertRaisesRegex(ValueError, "exact targeted bootstrap managed state"):
                    verify(candidate, cluster_state=bootstrap_state | {"resources": resources[:-1]})

        certificate = copy.deepcopy(plan)
        certificate["variables"]["certificate_generation"] = {"value": "fixture-generation"}
        certificate_resources = [{"address": address, "mode": "managed", "values": {"id": address}}
                                 for address in ("terraform_data.certificate_activation[0]", "terraform_data.certificate_activation_refresh")]
        certificate_data = [{"address": address, "mode": "data", "values": {"id": address}}
                            for address in ("data.aws_secretsmanager_secret.certificate[0]",
                                            "data.aws_secretsmanager_secret.certificate_at_activation[0]",
                                            'data.kubernetes_resource.certificate_candidate["root"]',
                                            'data.kubernetes_resource.certificate_candidate["infrastructure"]',
                                            'data.kubernetes_resource.certificate_candidate["publisher"]',
                                            'data.kubernetes_resource.certificate_candidate["service_account"]',
                                            "data.aws_iam_role.certificate_at_activation[0]")]
        certificate["prior_state"]["values"]["root_module"]["resources"].extend(certificate_resources + certificate_data)
        certificate["resource_changes"].extend(
            resource | {"change": {"actions": ["delete"], "before": resource["values"], "after": None}}
            for resource in certificate_resources
        )
        with self.assertRaisesRegex(ValueError, "independently retained certificate store"):
            verify(certificate)
        arn = f"arn:aws:secretsmanager:{REGION}:{ACCOUNT}:secret:tls-certificate-AbCd12"
        certificate["prior_state"]["values"]["root_module"]["resources"][0]["values"]["outputs"]["certificate_secret_arn"] = arn
        state["outputs"]["certificate_secret_arn"] = {"value": arn}
        verify(certificate)
        state["outputs"].pop("certificate_secret_arn")

        outputs["runtime_access_fenced"] = False
        state["outputs"]["runtime_access_fenced"]["value"] = False
        with self.assertRaisesRegex(ValueError, "requires an applied infrastructure access fence"):
            verify(plan)
        # The same precisely configured child is valid during ordinary setup.
        # Unlike teardown, root creation needs the actual known archive configuration.
        from test_archive_generation import archive_snapshot
        root_fixture = archive_snapshot(None, historical=True)
        for resource in managed:
            if resource["address"] in root_fixture:
                resource["values"] = root_fixture[resource["address"]]["values"]
        for change in plan["resource_changes"]:
            if change["address"] in root_fixture:
                change["change"]["before"] = root_fixture[change["address"]]["values"]
        plan["planned_values"] = plan["prior_state"]["values"]
        plan["prior_state"] = {"values": {"root_module": {"resources": [remote]}}}
        for change in plan["resource_changes"]:
            change["change"].update(actions=["create"], after=change["change"]["before"], before=None)
        verify(plan, teardown=False)
        for action in (["delete"], ["delete", "create"], ["create", "delete"]):
            candidate = copy.deepcopy(plan)
            candidate["resource_changes"][0]["change"]["actions"] = action
            with self.subTest(action=action), self.assertRaisesRegex(ValueError, "Ordinary cluster setup cannot remove"):
                verify(candidate, teardown=False)
        for defect in ("import", "move", "deposed", "destructive-drift"):
            candidate = copy.deepcopy(plan)
            resource = candidate["resource_changes"][0]
            if defect == "import":
                resource["change"]["importing"] = {"id": "existing"}
            elif defect == "move":
                resource["previous_address"] = "terraform_data.old"
            elif defect == "deposed":
                resource["deposed"] = "fixture"
            else:
                candidate["resource_drift"] = [resource | {"change": {"actions": ["delete"]}}]
            with self.subTest(defect=defect), self.assertRaisesRegex(ValueError, "Ordinary cluster setup cannot remove"):
                verify(candidate, teardown=False)

    def test_receipt_creation_itself_rejects_partial_or_mismatched_commands(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            plan = root / "fixture.tfplan"
            self.assertEqual(validator.validate_planning_arguments(["plan", "-out=fixture.tfplan"], root, plan), (False, []))
            self.assertEqual(validator.validate_planning_arguments(["plan", "-refresh-only", "-out=fixture.tfplan"], root, plan), (True, []))
            for arguments in (["apply", "fixture.tfplan"], ["plan", "-target=aws_eks_cluster.this", "-out=fixture.tfplan"],
                              ["plan", "--exclude-file=fixture.txt", "-out=fixture.tfplan"], ["plan", "-refresh=false", "-out=fixture.tfplan"],
                              ["plan", "-out=other.tfplan"], ["plan", "-out=other.tfplan", "-out=fixture.tfplan"]):
                with self.subTest(arguments=arguments), self.assertRaises(ValueError):
                    validator.validate_planning_arguments(arguments, root, plan)

    def test_only_exact_cluster_bootstrap_targets_are_allowed(self):
        root = Path("/fixture")
        args = ["plan", "-out=fixture.tfplan"]
        helm = "-target=helm_release.argocd"
        revision = "-target=terraform_data.initial_revision"
        for options in ([helm], [helm, revision]):
            self.assertEqual(validator.validate_planning_arguments(args + options, root, root / "fixture.tfplan", mode="cluster"),
                             (False, [option.removeprefix("-target=") for option in options]))
        for options in ([revision], [helm, helm], [helm, revision, "-target=kubernetes_manifest.root"],
                        [helm, "-refresh-only"], [helm, "-exclude=terraform_data.site_values"]):
            with self.subTest(options=options), self.assertRaises(ValueError):
                validator.validate_planning_arguments(args + options, root, root / "fixture.tfplan", mode="cluster")

    def test_lambda_archive_binding_requires_exact_known_plan_hash_and_path(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            (root / ".terraform").mkdir()
            archive = root / ".terraform/deploy-function.zip"
            archive.write_bytes(ARCHIVE_BYTES)
            plan = setup_plan()
            self.assertEqual(validator.archive_binding(plan, root)["sha256"], hashlib.sha256(ARCHIVE_BYTES).hexdigest())
            for field, value in (("filename", "other.zip"), ("source_code_hash", "unknown")):
                defective = setup_plan()
                resource_values(defective, "aws_lambda_function.deploy")[field] = value
                with self.subTest(field=field), self.assertRaises(ValueError):
                    validator.archive_binding(defective, root)
            plan["resource_changes"][-1]["change"]["after_unknown"] = {"source_code_hash": True}
            with self.assertRaisesRegex(ValueError, "unknown or inconsistent"):
                validator.archive_binding(plan, root)
            archive.unlink()
            with self.assertRaisesRegex(ValueError, "missing"):
                validator.archive_binding(setup_plan(), root)
            self.assertIsNone(validator.archive_binding(removal_plan(), root))
            # A checkout with another function, or without a built one, can record what the refresh read.
            self.assertIsNone(validator.archive_binding(refresh_plan(), root))
            archive.write_bytes(b"another function")
            self.assertIsNone(validator.archive_binding(refresh_plan(), root))
            with self.assertRaisesRegex(ValueError, "do not match"):
                validator.archive_binding(setup_plan(), root)

    def test_variable_input_binding_covers_implicit_and_explicit_files(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            for name in ("terraform.tfvars", "terraform.tfvars.json", "a.auto.tfvars", "b.auto.tfvars.json", "fixture.tfvars"):
                (root / name).write_text("synthetic")
            explicit = validator.explicit_variable_files(["plan", "-var-file=fixture.tfvars", "--var-file", "terraform.tfvars", "-var", "test=fixture"], root)
            self.assertEqual(explicit, [str(root / "fixture.tfvars"), str(root / "terraform.tfvars")])
            original = validator.variable_inputs(root, explicit)
            self.assertEqual(len(original["implicit"]), 4)
            self.assertEqual(len(original["explicit"]), 2)
            self.assertNotIn("synthetic", json.dumps(original))
            for name in ("terraform.tfvars", "terraform.tfvars.json", "a.auto.tfvars", "b.auto.tfvars.json", "fixture.tfvars"):
                path = root / name
                path.write_text("changed")
                with self.subTest(name=name):
                    self.assertNotEqual(validator.variable_inputs(root, explicit), original)
                path.write_text("synthetic")

    def test_an_interrupted_write_leaves_no_ledger_record(self):
        with tempfile.TemporaryDirectory() as directory:
            ledger = Path(directory)
            # A partial record would stop every later plan.
            for name, mode in (("interrupted.issued", 0o400), ("interrupted.trove-receipt", 0o600)):
                with patch.object(validator.os, "fsync", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
                    validator.write_ledger_entry(ledger / name, {"plan": "other"}, mode)
                with patch.object(validator.json, "dump", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
                    validator.write_ledger_entry(ledger / name, {"plan": "other"}, mode)
                self.assertFalse([path for path in ledger.iterdir() if "interrupted" in path.name])
                validator.write_ledger_entry(ledger / name, {"plan": "other"}, mode)
                self.assertRaises(FileExistsError, validator.write_ledger_entry, ledger / name, {"plan": "another"}, mode)
                self.assertEqual(((ledger / name).stat().st_mode & 0o777, json.loads((ledger / name).read_text())), (mode, {"plan": "other"}))
                (ledger / name).unlink()

    def test_operator_verifies_before_apply(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "TroveInfrastructure"
            account = root / "aws/account"
            account.mkdir(parents=True)
            config = root / "terraform/aws"
            config.mkdir(parents=True)
            (config.parent / "aws-cluster").mkdir()
            tools = root / "tools"
            tools.mkdir()
            shutil.copyfile(ROOT / "aws/account/tofu-operator.sh", account / "tofu-operator.sh")
            shutil.copyfile(ROOT / "tools/verify_aws_runtime_plan.py", tools / "verify_aws_runtime_plan.py")
            shutil.copyfile(ROOT / "tools/certificate_publisher_identity.py", tools / "certificate_publisher_identity.py")
            shutil.copyfile(ROOT / "tools/archive_generation.py", tools / "archive_generation.py")
            operator = account / "aws-operator.sh"
            operator.write_text('#!/usr/bin/env bash\nexec "$@"\n')
            operator.chmod(0o700)
            (config / ".terraform.lock.hcl").write_text("fixture")
            (config / ".terraform").mkdir()
            backend = config / ".terraform/terraform.tfstate"
            backend_config = {"bucket": f"trove-dev-tofu-state-{ACCOUNT}", "key": "aws/terraform.tfstate", "region": REGION}
            backend.write_text(json.dumps({"backend": {"type": "s3", "config": backend_config}}))
            cluster = config.parent / "aws-cluster"
            (cluster / ".terraform").mkdir()
            cluster_backend = cluster / ".terraform/terraform.tfstate"
            cluster_backend_config = backend_config | {"key": "aws-cluster/terraform.tfstate"}
            cluster_backend.write_text(json.dumps({"backend": {"type": "s3", "config": cluster_backend_config}}))
            aws = Path(directory) / "aws"
            aws.write_text("""#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
if args[0] == 'sts':
    result = {"Account": os.environ.get("MOCK_ACCOUNT", "111122223333"),
              "Arn": os.environ.get("MOCK_ROLE", "arn:aws:sts::111122223333:assumed-role/trove-dev-deployer/test")}
elif os.environ.get('BACKUP_READS') and ('trove-dev-backups-example' in args or 'describe-cluster' in args or
        any(arg.endswith('-backup') for arg in args)):
    reads = json.loads(Path(os.environ['BACKUP_READS']).read_text())
    service = next(s for s in ('iam', 's3api', 'eks') if s in args)
    operation = args[args.index(service) + 1]
    if operation == os.environ.get('DENIED_BACKUP_READ'):
        sys.exit(254)
    if service == 's3api':
        assert args[args.index('--expected-bucket-owner') + 1] == '111122223333'
        assert args[args.index('--bucket') + 1] == 'trove-dev-backups-example'
        if operation == 'get-bucket-replication':
            print('An error occurred (ReplicationConfigurationNotFoundError) when calling the GetBucketReplication operation: synthetic', file=sys.stderr)
            sys.exit(254)
    if service == 'iam':
        reads = reads[args[args.index('--role-name') + 1]]
    result = reads[operation]
elif any(operation in args for operation in ('describe-cluster', 'get-role', 'list-role-policies',
                                             'list-attached-role-policies', 'get-role-policy')):
    operation = next(operation for operation in ('describe-cluster', 'get-role', 'list-role-policies',
                                                  'list-attached-role-policies', 'get-role-policy') if operation in args)
    result = json.loads(Path(os.environ['PUBLISHER_OBSERVATIONS']).read_text())[operation]
    if operation == 'get-role-policy' and os.environ.get('BAD_PUBLISHER_POLICY'):
        result['PolicyDocument'] = {'Version': '2012-10-17', 'Statement': []}
elif 'describe-secret' in args:
    arn = args[args.index('--secret-id') + 1]
    late = os.environ.get('LATE_CERTIFICATE_GENERATION')
    changed = bool(late and Path(late).exists())
    if late:
        Path(late).touch()
    active = 'fixture-generation' if changed else os.environ.get('ACTIVE_CERTIFICATE_GENERATION')
    result = {'ARN': arn, 'Name': 'tls-certificate', 'Tags': [{'Key': 'ActiveGeneration', 'Value': active}] if active else []}
elif 'get-resource-policy' in args:
    arn = args[args.index('--secret-id') + 1]
    late = os.environ.get('LATE_CERTIFICATE_POLICY')
    changed = bool(late and Path(late).exists())
    if late:
        Path(late).touch()
    policy = json.loads(os.environ['CLOSED_CERTIFICATE_POLICY'])
    if changed or os.environ.get('OPEN_CERTIFICATE_POLICY'):
        policy['Statement'][0]['Condition']['StringNotLike'] = {'aws:userid': 'AROA11111111111111111:*'}
    result = {'ARN': arn, 'Name': 'tls-certificate', 'ResourcePolicy': json.dumps(policy)}
elif 'get-bucket-policy' in args:
    bucket = args[args.index('--bucket') + 1]
    policies = json.loads(Path(os.environ['FENCE_POLICIES']).read_text())
    if os.environ.get('REORDER_BUCKET') == bucket:
        policies[bucket]['Statement'].reverse()
    result = {'Policy': json.dumps(policies[bucket])}
    if os.environ.get('BAD_BUCKET') == bucket:
        result = {'Policy': '{}'}
elif 'list-resource-record-sets' in args:
    late = os.environ.get('LATE_DNS_READ')
    changed = bool(late and Path(late).exists())
    if late:
        Path(late).touch()
    result = {'ResourceRecordSets': [{'Name': 'dev.trove.example.org.'}] if os.environ.get('LIVE_DNS') or changed else []}
elif 'list-access-entries' in args:
    result = {'accessEntries': ['arn:aws:iam::111122223333:role/trove-dev-deploy'] if os.environ.get('LIVE_ENTRY') else []}
else:
    sys.exit(1)
print(json.dumps(result))
""")
            aws.chmod(0o700)
            archive = config / ".terraform/deploy-function.zip"
            archive.write_bytes(ARCHIVE_BYTES)
            source = config / "main.tf"
            source.write_text("fixture")
            for name in ("deploy_function.py", "set_aws_revision.py"):
                (tools / name).write_text("fixture")
            tofu = Path(directory) / "tofu"
            tofu.write_text('''#!/usr/bin/env bash
set -euo pipefail
cd "${1#-chdir=}"
if [ -n "${SETUP_WORK:-}" ]; then
  [ "$TF_DATA_DIR" = "$SETUP_WORK/data-${PWD##*/}" ] || exit 11
fi
if [ "$2" = state ]; then
  if [ "${PWD##*/}" = aws-cluster ]; then
    if [ -n "${LATE_CLUSTER_STATE:-}" ]; then
      if [ -f "$CLUSTER_READS" ]; then cat "$LATE_CLUSTER_STATE"; exit; fi
      touch "$CLUSTER_READS"
    fi
    cat "$CLUSTER_STATE"; exit
  fi
  if [ -n "${LATE_INFRA_STATE:-}" ]; then
    if [ -f "$STATE_READS" ]; then cat "$LATE_INFRA_STATE"; exit; fi
    touch "$STATE_READS"
  fi
  cat "$INFRA_STATE"; exit
fi
if [ "$2" = workspace ]; then
  if [ "${PWD##*/}" = aws-cluster ]; then printf '%s\n' "${MOCK_CLUSTER_WORKSPACE:-default}"; exit; fi
  printf '%s\n' "${MOCK_WORKSPACE:-default}"; exit
fi
printf '%s\\n' "$2" >> "$CALLS"
if [ "$2" = show ]; then cat "$4"; fi
if [ "$2" = apply ] && [ "${FAIL_APPLY:-}" = yes ]; then exit 9; fi
if [ "$2" = plan ]; then
  DESTINATION=""
  for ARGUMENT in "$@"; do
    if [[ "$ARGUMENT" == -out=* ]]; then DESTINATION="${ARGUMENT#-out=}"; fi
  done
  [ -n "$DESTINATION" ] && cp "$PLAN_JSON" "$DESTINATION"
  for ARGUMENT in "$@"; do
    if [ "$ARGUMENT" = -detailed-exitcode ]; then exit 2; fi
  done
fi
''')
            tofu.chmod(0o700)
            plan_file = Path(directory) / "plan.json"
            saved = config / "fixture.tfplan"
            receipt = config / "fixture.tfplan.trove-receipt"
            calls = Path(directory) / "calls"
            state_file = Path(directory) / "infra-state.json"
            applied_outputs = {"account_id": ACCOUNT, "region": REGION, "runtime_enabled": True,
                               "runtime_access_fenced": True} | RUNTIME_OUTPUTS | BUCKET_OUTPUTS
            applied_state = {"lineage": "fixture-lineage", "serial": 1,
                             "outputs": {name: {"value": value} for name, value in applied_outputs.items()},
                             "resources": []}
            state_file.write_text(json.dumps(applied_state))
            cluster_state_file = Path(directory) / "cluster-state.json"
            empty_cluster = {"version": 4, "lineage": "fixture-cluster-lineage", "serial": 7, "resources": []}
            cluster_state_file.write_text(json.dumps(empty_cluster))
            policies = Path(directory) / "policies.json"
            policies.write_text(json.dumps({BUCKET_OUTPUTS[output]: fenced_policy(name, BUCKET_OUTPUTS[output])
                                            for name, output in validator.PERSISTENT_BUCKETS.items()}))
            env = {"PATH": f"{directory}:{os.environ['PATH']}", "CALLS": str(calls), "PLAN_JSON": str(plan_file),
                   "AWS_REGION": REGION, "AWS_DEFAULT_REGION": REGION, "INFRA_STATE": str(state_file),
                   "FENCE_POLICIES": str(policies), "CLUSTER_STATE": str(cluster_state_file)}
            command = ["bash", str(account / "tofu-operator.sh"), str(config)]

            def run(arguments, *, expected=0, environment=env):
                result = subprocess.run(command + arguments, env=environment, capture_output=True, text=True)
                self.assertEqual(result.returncode, expected, result.stderr)
                return result

            def generate(plan, *, setup=False, refresh=False, detailed=False, expected=0, extra=(), environment=env):
                plan_file.write_text(json.dumps(plan))
                arguments = (["--setup"] if setup else []) + ["plan", "-out=fixture.tfplan"]
                if refresh:
                    arguments.append("-refresh-only")
                if detailed:
                    arguments.append("-detailed-exitcode")
                calls.write_text("")
                run(arguments + list(extra), expected=expected, environment=environment)

            for arguments in (["plan"], ["plan", "-refresh=false", "-out=fixture.tfplan"],
                              ["plan", "-target=aws_eks_cluster.this", "-out=fixture.tfplan"], ["apply"],
                              ["plan", "-target-file=fixture.txt", "-out=fixture.tfplan"],
                              ["plan", "-target-file", "fixture.txt", "-out=fixture.tfplan"],
                              ["plan", "--exclude-file=fixture.txt", "-out=fixture.tfplan"],
                              ["plan", "-exclude-file", "fixture.txt", "-out=fixture.tfplan"],
                              ["apply", "-refresh-only"], ["refresh"], ["import", "fixture", "fixture"],
                              ["state", "rm", "fixture"], ["workspace", "new", "fixture"],
                              ["init", "-migrate-state"], ["init", "-force-copy"], ["providers", "lock"],
                              ["--policy-change", "plan", "-out=fixture.tfplan"]):
                with self.subTest(arguments=arguments):
                    run(arguments, expected=1)
                    self.assertFalse(calls.exists())
            outside = Path(directory) / "arbitrary"
            outside.mkdir()
            for action in ("apply", "destroy", "import", "plan"):
                result = subprocess.run([*command[:-1], str(outside), action], env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 1)
                self.assertFalse(calls.exists())
            result = run(["plan", "-out=fixture.tfplan"], expected=1, environment=env | {"MOCK_WORKSPACE": "different"})
            self.assertIn("must use the default OpenTofu workspace", result.stderr)
            self.assertFalse(calls.exists())
            run(["output", "-raw", "artifact_bucket"])
            run(["init", "-backend-config=backend.hcl"])
            self.assertEqual(calls.read_text().splitlines(), ["output", "init"])
            calls.unlink()
            descriptor = os.open(config, os.O_RDONLY)
            try:
                fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
                run(["plan", "-out=fixture.tfplan"], expected=1)
                self.assertFalse(calls.exists())
            finally:
                os.close(descriptor)
            # An otherwise valid arbitrary saved plan cannot be applied.
            saved.write_text(json.dumps(removal_plan()))
            saved.chmod(0o600)
            run(["apply", "fixture.tfplan"], expected=1)
            self.assertFalse(calls.exists())
            self.assertFalse(receipt.exists())
            plan = removal_plan()
            plan["checks"][0]["status"] = "unknown"
            generate(plan, expected=1)
            self.assertFalse(receipt.exists())
            self.assertEqual(calls.read_text().splitlines(), ["plan", "show"])
            generate(removal_plan())
            self.assertEqual(receipt.stat().st_mode & 0o777, 0o600)
            removal = json.loads(receipt.read_text())["removal_fence"]
            cluster_evidence = removal["cluster"]
            self.assertEqual(cluster_evidence["backend"]["key"], cluster_backend_config["key"])
            self.assertEqual(cluster_evidence["state_lineage"], empty_cluster["lineage"])
            self.assertEqual(cluster_evidence["state_serial"], empty_cluster["serial"])
            self.assertEqual(cluster_evidence["managed_inventory"], [])
            run(["--setup", "apply", "fixture.tfplan"], expected=1)
            run(["apply", "fixture.tfplan"], expected=1, environment=env | {"TROVE_ENVIRONMENT": "prod"})
            other = config / "copied.tfplan"
            shutil.copyfile(saved, other)
            shutil.copyfile(receipt, config / "copied.tfplan.trove-receipt")
            other.chmod(0o600)
            (config / "copied.tfplan.trove-receipt").chmod(0o600)
            run(["apply", other.name], expected=1)
            self.assertEqual(calls.read_text().splitlines(), ["plan", "show"])
            original = saved.read_bytes()
            saved.write_bytes(original + b" ")
            run(["apply", "fixture.tfplan"], expected=1)
            saved.write_bytes(original)
            source.write_text("changed configuration")
            run(["apply", "fixture.tfplan"], expected=1)
            source.write_text("fixture")
            for name in ("override.tofu", "override.tofu.json"):
                override = config / name
                override.write_text("synthetic")
                run(["apply", "fixture.tfplan"], expected=1)
                override.unlink()
            for altered in ({"MOCK_ACCOUNT": "222233334444"}, {"MOCK_ROLE": "arn:aws:sts::111122223333:assumed-role/not-deployer/test"},
                            {"AWS_REGION": "us-east-1", "AWS_DEFAULT_REGION": "us-east-1"}, {"MOCK_WORKSPACE": "different"}):
                run(["apply", "fixture.tfplan"], expected=1, environment=env | altered)
            for key, value in (("key", "different-state"), ("bucket", "different-bucket"), ("region", "us-east-1")):
                backend.write_text(json.dumps({"backend": {"type": "s3", "config": backend_config | {key: value}}}))
                run(["apply", "fixture.tfplan"], expected=1)
            backend.write_text(json.dumps({"backend": {"type": "s3", "config": backend_config}}))
            self.assertEqual(calls.read_text().splitlines(), ["plan", "show"])
            for key, value in (("key", backend_config["key"]), ("key", "other/terraform.tfstate"),
                               ("bucket", "other-bucket"), ("region", "us-east-1")):
                cluster_backend.write_text(json.dumps({"backend": {"type": "s3", "config": cluster_backend_config | {key: value}}}))
                calls.write_text("")
                run(["apply", "fixture.tfplan"], expected=1)
                self.assertNotIn("apply", calls.read_text().splitlines())
            cluster_backend.write_text(json.dumps({"backend": {"type": "s3", "config": cluster_backend_config}}))
            run(["apply", "fixture.tfplan"], expected=1, environment=env | {"MOCK_CLUSTER_WORKSPACE": "different"})
            cluster_backend.unlink()
            run(["apply", "fixture.tfplan"], expected=1)
            cluster_backend.write_text(json.dumps({"backend": {"type": "s3", "config": cluster_backend_config}}))
            nonempty = empty_cluster | {"resources": [{"mode": "managed", "type": "helm_release", "name": "argocd", "instances": [{}]}]}
            for changed in (nonempty, empty_cluster | {"serial": 8}, empty_cluster | {"lineage": "replacement"},
                            empty_cluster | {"resources": [{"mode": "unknown"}]}, empty_cluster | {"resources": None},
                            empty_cluster | {"version": 5}):
                with self.subTest(cluster_state=changed):
                    cluster_state_file.write_text(json.dumps(changed))
                    calls.write_text("")
                    run(["apply", "fixture.tfplan"], expected=1)
                    self.assertNotIn("apply", calls.read_text().splitlines())
            cluster_state_file.write_text(json.dumps(empty_cluster))
            for altered in ({"BAD_BUCKET": BUCKET_OUTPUTS["artifact_bucket"]}, {"BAD_BUCKET": BUCKET_OUTPUTS["backup_bucket"]},
                            {"REORDER_BUCKET": BUCKET_OUTPUTS["artifact_bucket"]}, {"REORDER_BUCKET": BUCKET_OUTPUTS["backup_bucket"]},
                            {"LIVE_DNS": "yes"}, {"LIVE_ENTRY": "yes"}):
                calls.write_text("")
                run(["apply", "fixture.tfplan"], expected=1, environment=env | altered)
                self.assertNotIn("apply", calls.read_text().splitlines())
            calls.write_text("plan\nshow\n")
            run(["apply", "fixture.tfplan"])
            self.assertFalse(receipt.exists())
            self.assertEqual(calls.read_text().splitlines(), ["plan", "show", "show", "apply"])
            run(["apply", "fixture.tfplan"], expected=1)
            work = Path(directory).resolve()
            for name, source_backend in (("aws", backend), ("aws-cluster", cluster_backend)):
                data = work / f"data-{name}"
                data.mkdir()
                shutil.copyfile(source_backend, data / "terraform.tfstate")
            infrastructure_data = str(work / "data-aws")
            cluster_data = str(work / "data-aws-cluster")
            isolated = env | {"SETUP_WORK": str(work), "TF_DATA_DIR": infrastructure_data}
            peer = ["--cluster-data-dir", cluster_data]
            plan_args = ["plan", "-out=fixture.tfplan"]
            apply = ["apply", "fixture.tfplan"]
            plan_file.write_text(json.dumps(removal_plan()))
            for options in ([], ["--cluster-data-dir", "relative"], ["--cluster-data-dir", infrastructure_data],
                            ["--infrastructure-data-dir", cluster_data]):
                run(options + plan_args, expected=1, environment=isolated)
                self.assertFalse(receipt.exists())
            run(peer + plan_args, environment=isolated)
            issuance = json.loads(receipt.read_text())
            self.assertEqual(issuance["operator"]["backend"]["data_directory"], infrastructure_data)
            self.assertEqual(issuance["removal_fence"]["cluster"]["backend"]["data_directory"], cluster_data)
            alternate = work / "alternate-cluster"
            shutil.copytree(cluster_data, alternate)
            calls.write_text("")
            run(["--cluster-data-dir", str(alternate)] + apply, expected=1,
                environment=env | {"TF_DATA_DIR": infrastructure_data})
            self.assertNotIn("apply", calls.read_text().splitlines())
            run(peer + apply, environment=isolated)
            # An independently empty cluster state must still be empty and identical immediately before apply.
            for changed in (nonempty, empty_cluster | {"serial": 8}):
                run(peer + plan_args, environment=isolated)
                late_cluster = Path(directory) / "late-cluster-state.json"
                late_cluster.write_text(json.dumps(changed))
                cluster_reads = Path(directory) / "cluster-reads"
                cluster_reads.unlink(missing_ok=True)
                calls.write_text("")
                run(peer + apply, expected=1, environment=isolated | {
                    "LATE_CLUSTER_STATE": str(late_cluster), "CLUSTER_READS": str(cluster_reads)})
                self.assertTrue(cluster_reads.exists())
                self.assertNotIn("apply", calls.read_text().splitlines())
                self.assertFalse(receipt.exists())
            cluster_state_file.write_text(json.dumps(nonempty))
            generate(removal_plan(), expected=1)
            self.assertFalse(receipt.exists())
            cluster_state_file.write_text(json.dumps(empty_cluster))
            # A copied receipt is unusable even after an actual apply failure.
            generate(removal_plan())
            late_dns = Path(directory) / "late-dns-read"
            calls.write_text("")
            run(["apply", "fixture.tfplan"], expected=1, environment=env | {"LATE_DNS_READ": str(late_dns)})
            self.assertTrue(late_dns.exists())
            self.assertNotIn("apply", calls.read_text().splitlines())
            run(["apply", "fixture.tfplan"], expected=1)
            generate(removal_plan())
            issued = receipt.read_bytes()
            identifier = json.loads(issued)["receipt_id"]
            ledger = config / ".trove-plan-ledger"
            self.assertEqual(ledger.stat().st_mode & 0o777, 0o700)
            issue = ledger / f"{identifier}.issued"
            self.assertEqual(issue.stat().st_mode & 0o777, 0o400)
            # A sidecar alone cannot authorize apply after issuance evidence is lost.
            withheld = ledger / "withheld-synthetic-issue"
            issue.rename(withheld)
            calls.write_text("")
            run(["apply", "fixture.tfplan"], expected=1)
            self.assertEqual(calls.read_text(), "")
            withheld.rename(issue)
            run(["apply", "fixture.tfplan"], expected=9, environment=env | {"FAIL_APPLY": "yes"})
            self.assertTrue((ledger / f"{identifier}.consumed").is_file())
            self.assertEqual((ledger / f"{identifier}.consumed").stat().st_mode & 0o777, 0o400)
            receipt.write_bytes(issued)
            receipt.chmod(0o600)
            calls.write_text("")
            run(["apply", "fixture.tfplan"], expected=1)
            self.assertEqual(calls.read_text(), "")
            # Replanning uses a new issuance even when an old sidecar was restored.
            generate(removal_plan())
            self.assertNotEqual(json.loads(receipt.read_text())["receipt_id"], identifier)
            unconsumed = receipt.read_bytes()
            old_identifier = json.loads(unconsumed)["receipt_id"]
            receipt.unlink()
            generate(removal_plan())
            self.assertTrue((ledger / f"{old_identifier}.consumed").is_file())
            replacement = receipt.read_bytes()
            receipt.write_bytes(unconsumed)
            calls.write_text("")
            run(["apply", "fixture.tfplan"], expected=1)
            self.assertEqual(calls.read_text(), "")
            receipt.write_bytes(replacement)
            run(["apply", "fixture.tfplan"])
            # A removal that stopped continues. The operator compares the remaining publisher role with the live one.
            stopped = add_remaining_publisher(stopped_removal_plan())
            certificate = {name: item["value"] for name, item in stopped["planned_values"]["outputs"].items()
                           if name.startswith("certificate_")}
            disabled = {name: value for name, value in applied_outputs.items() if name not in RUNTIME_OUTPUTS}
            state_file.write_text(json.dumps(applied_state | {"outputs": {
                name: {"value": value} for name, value in (disabled | certificate | {"runtime_enabled": False}).items()}}))
            role = stopped["resource_changes"][-1]["change"]["before"]
            observations = Path(directory) / "remaining-publisher.json"
            stopped_env = env | {"PUBLISHER_OBSERVATIONS": str(observations), "CLOSED_CERTIFICATE_POLICY": json.dumps(
                validator.retained_policy(certificate["certificate_secret_arn"], "dev"))}
            live_role = {"RoleName": role["name"], "RoleId": role["unique_id"], "Arn": role["arn"]}
            observations.write_text(json.dumps({"get-role": {"Role": live_role | {"RoleId": "AROA" + "2" * 17}}}))
            generate(stopped, expected=1, environment=stopped_env)
            observations.write_text(json.dumps({"get-role": {"Role": live_role}}))
            # The cluster is left, so the deployment role must still have no access entry.
            generate(stopped, expected=1, environment=stopped_env | {"LIVE_ENTRY": "yes"})
            generate(stopped, environment=stopped_env)
            fence = json.loads(receipt.read_text())["removal_fence"]["fence"]
            self.assertEqual(fence["publisher"]["role_id"], role["unique_id"])
            self.assertEqual(fence["access"], {
                "cluster": "trove-dev", "principal": f"arn:aws:iam::{ACCOUNT}:role/trove-dev-deploy"})
            run(["apply", "fixture.tfplan"], expected=1, environment=stopped_env | {"LIVE_ENTRY": "yes"})
            generate(stopped, environment=stopped_env)
            run(["apply", "fixture.tfplan"], environment=stopped_env)
            # Without the cluster there is no access entry to read.
            for resources in (stopped["prior_state"]["values"]["root_module"]["resources"], stopped["resource_changes"]):
                resources[:] = [item for item in resources if item["address"] != "aws_eks_cluster.this"]
            generate(stopped, environment=stopped_env | {"LIVE_ENTRY": "yes"})
            self.assertNotIn("access", json.loads(receipt.read_text())["removal_fence"]["fence"])
            state_file.write_text(json.dumps(applied_state))
            # Setup validates detailed-exitcode and refresh plans in the same way.
            implicit = config / "terraform.tfvars"
            implicit.write_text("synthetic")
            explicit = Path(directory) / "site.tfvars"
            explicit.write_text("synthetic external input")
            auto = config / "site.auto.tfvars.json"
            auto.write_text("{}")
            generate(setup_plan(), setup=True, detailed=True, expected=2,
                     extra=("-var-file", str(explicit), "-var=example=synthetic-cli-value"))
            contents = receipt.read_text()
            self.assertNotIn("synthetic-cli-value", contents)
            self.assertNotIn("synthetic external input", contents)
            run(["apply", "fixture.tfplan"], expected=1)
            for path in (implicit, explicit, auto):
                original = path.read_bytes()
                path.write_bytes(original + b" changed")
                run(["--setup", "apply", "fixture.tfplan"], expected=1)
                path.write_bytes(original)
            added = config / "unexpected.auto.tfvars"
            added.write_text("synthetic")
            run(["--setup", "apply", "fixture.tfplan"], expected=1)
            added.unlink()
            run(["--setup", "apply", "fixture.tfplan"], expected=1, environment=env | {"TF_VAR_example": "changed"})
            archive.write_bytes(b"different archive bytes")
            run(["--setup", "apply", "fixture.tfplan"], expected=1)
            archive.write_bytes(ARCHIVE_BYTES)
            calls.write_text("plan\nshow\n")
            run(["--setup", "apply", "fixture.tfplan"])
            self.assertEqual(calls.read_text().splitlines(), ["plan", "show", "show", "apply"])
            plan = setup_plan()
            runtime = next(resource for resource in plan["resource_changes"] if resource["address"] == "aws_eks_cluster.this")
            runtime["change"]["actions"] = ["delete", "create"]
            generate(plan, setup=True, expected=1)
            self.assertFalse(receipt.exists())
            plan = setup_plan()
            resource_values(plan, "aws_lambda_function.deploy")["source_code_hash"] = "wrong"
            generate(plan, setup=True, expected=1)
            self.assertFalse(receipt.exists())
            plan, protected, reads = protected_fixture()
            protected["resources"].extend(applied_state["resources"])
            state_file.write_text(json.dumps(protected))
            backup_reads = Path(directory) / "backup-reads.json"
            backup_reads.write_text(json.dumps(reads))
            env["BACKUP_READS"] = str(backup_reads)
            generate(plan, setup=True, expected=1, environment=env | {"DENIED_BACKUP_READ": "get-bucket-versioning"})
            self.assertFalse(receipt.exists())
            generate(plan, setup=True)
            self.assertIn("backup_retention", json.loads(receipt.read_text()))
            with patch.dict(reads["get-bucket-lifecycle-configuration"], TransitionDefaultMinimumObjectSize="all_storage_classes_128K"):
                backup_reads.write_text(json.dumps(reads))
                run(["--setup", "apply", "fixture.tfplan"], expected=1)
                self.assertNotIn("apply", calls.read_text().splitlines())
            backup_reads.write_text(json.dumps(reads))
            ordinary = copy.deepcopy(plan)
            as_refresh_only(plan)
            generate(plan, setup=True, refresh=True)
            run(["--setup", "apply", "fixture.tfplan"])
            self.assertEqual(calls.read_text().splitlines(), ["plan", "show", "show", "apply"])
            generate(plan, setup=True, expected=1)
            generate(ordinary, setup=True, refresh=True, expected=1)
            self.assertFalse(receipt.exists())
            # OpenTofu records the flags of the command line as text.
            for name, value in (("runtime_enabled", "true"), ("runtime_access_fenced", "false")):
                ordinary["variables"][name]["value"] = value
            generate(ordinary, setup=True, extra=("-var=runtime_enabled=true", "-var=runtime_access_fenced=false"))
            bound = json.loads(receipt.read_text())
            self.assertEqual(bound["planned_variables_sha256"], validator.digest_json(ordinary["variables"]))
            self.assertIsNotNone(bound["archive"])
            run(["--setup", "apply", "fixture.tfplan"])
            self.assertEqual(calls.read_text().splitlines(), ["plan", "show", "show", "apply"])
            plan = setup_plan()
            plan["variables"]["environment"]["value"] = "prod"
            generate(plan, setup=True, expected=1)
            self.assertFalse(receipt.exists())
            plan = refresh_plan()
            set_flag(plan, "runtime_access_fenced", False, True)
            generate(plan, setup=True, refresh=True, expected=1)
            self.assertFalse(receipt.exists())

            plan = reopening_plan()
            plan["recovery_authorization"] = {"verified": True}
            generate(plan, expected=1)
            self.assertFalse(receipt.exists())
            run(["apply", "fixture.tfplan"], expected=1)
            self.assertNotIn("apply", calls.read_text().splitlines())
            plan = setup_plan()
            resource_values(plan, "data.aws_caller_identity.current")["arn"] = f"arn:aws:sts::{ACCOUNT}:assumed-role/other-role/session"
            generate(plan, setup=True, expected=1)
            self.assertFalse(receipt.exists())

            plan = protected_fixture()[0]
            set_policy(plan, DESIRED_POLICY)
            plan_file.write_text(json.dumps(plan))
            omitted_policy = {"mode": "disposable"}
            desired = ["--policy-change", "--desired-policy", json.dumps(omitted_policy)]
            wrong = ["--policy-change", "--desired-policy", json.dumps(POLICY)]
            run(wrong + ["plan", "-out=fixture.tfplan"], expected=1)
            run(desired + ["plan", "-out=fixture.tfplan"])
            self.assertEqual(json.loads(receipt.read_text())["desired_policy"], omitted_policy)
            run(wrong + ["apply", "fixture.tfplan"], expected=1)
            self.assertFalse(json.loads(receipt.read_text())["backup_retention"]["legacy"])
            with patch.dict(reads["get-bucket-versioning"], Status="Suspended"):
                backup_reads.write_text(json.dumps(reads))
                run(desired + ["apply", "fixture.tfplan"], expected=1)
                self.assertTrue(receipt.exists())
            backup_reads.write_text(json.dumps(reads))
            run(desired + ["apply", "fixture.tfplan"])
            del env["BACKUP_READS"]
            state_file.write_text(json.dumps(applied_state))

            # Certificate publisher creation must read the fence at issuance,
            # on apply validation, and again immediately before invoking apply.
            for create_plan, mode in ((setup_plan, ["--setup"]), (restoration_plan, [])):
                plan = add_certificate_publisher_creation(create_plan())
                arn = plan["variables"]["certificate_secret_arn"]["value"]
                cert_env = env | {"CLOSED_CERTIFICATE_POLICY": json.dumps(validator.retained_policy(arn, "dev"))}
                for alteration in ({"OPEN_CERTIFICATE_POLICY": "yes"},
                                   {"ACTIVE_CERTIFICATE_GENERATION": "fixture-generation"},
                                   {"ACTIVE_CERTIFICATE_GENERATION": "different-generation"}):
                    with self.subTest(mode=mode, alteration=alteration):
                        generate(plan, setup=bool(mode), expected=1, environment=cert_env | alteration)
                        self.assertFalse(receipt.exists())
                        generate(plan, setup=bool(mode), environment=cert_env)
                        run(mode + ["apply", "fixture.tfplan"], expected=1, environment=cert_env | alteration)
                        self.assertNotIn("apply", calls.read_text().splitlines())
                for change in ("LATE_CERTIFICATE_POLICY", "LATE_CERTIFICATE_GENERATION"):
                    with self.subTest(mode=mode, change=change):
                        generate(plan, setup=bool(mode), environment=cert_env)
                        marker = Path(directory) / f"{create_plan.__name__}-{change}"
                        result = run(mode + ["apply", "fixture.tfplan"], expected=1, environment=cert_env | {change: str(marker)})
                        self.assertTrue(marker.exists())
                        self.assertIn("certificate store", result.stderr)
                        self.assertFalse(receipt.exists())
                        self.assertNotIn("apply", calls.read_text().splitlines())
                generate(plan, setup=bool(mode), environment=cert_env)
                self.assertEqual(json.loads(receipt.read_text())["publisher_creation_fence"]["arn"], arn)
                run(mode + ["apply", "fixture.tfplan"], environment=cert_env)
                self.assertEqual(calls.read_text().splitlines(), ["plan", "show", "show", "apply"])

            # Cluster saved plans bind the current infrastructure state revision,
            # and use a distinct explicit teardown mode while the runtime is fenced.
            (cluster / ".terraform.lock.hcl").write_text("fixture")
            (cluster / "main.tf").write_text("fixture")
            for name in ("tools/setup.py", "argocd-apps/aws/project.yaml", "argocd-apps/aws/root-app.yaml",
                         "bootstrap/helm-values/base.yaml", "bootstrap/helm-values/aws.yaml"):
                source_file = root / name
                source_file.parent.mkdir(parents=True, exist_ok=True)
                source_file.write_text("fixture")
            state_file = Path(directory) / "infra-state.json"
            cluster_env = env | {"INFRA_STATE": str(state_file), "BACKUP_READS": str(backup_reads)}
            command = ["bash", str(account / "tofu-operator.sh"), str(cluster)]
            receipt = cluster / "fixture.tfplan.trove-receipt"
            outputs = applied_outputs | {key: item["value"] for key, item in protected["outputs"].items()} | {
                "archive_generation": GENERATION}

            def state(serial, values, resources=None):
                state_file.write_text(json.dumps({"version": 4, "lineage": "fixture-lineage", "serial": serial,
                                                  "outputs": {name: {"value": value} for name, value in values.items()},
                                                  "resources": protected["resources"] if resources is None else resources}))

            def cluster_plan(values, *, teardown=False):
                remote = {"address": "data.terraform_remote_state.infrastructure", "mode": "data", "values": {
                    "backend": "s3", "config": backend_config, "outputs": values}}
                managed = {"address": "helm_release.argocd", "mode": "managed", "values": {"id": "fixture"}}
                return {"errored": False, "variables": {"region": {"value": REGION},
                            "state_bucket": {"value": backend_config["bucket"]},
                            "infrastructure_state_key": {"value": backend_config["key"]}, "inference_provider": {"value": None},
                            "archive_generation": {"value": GENERATION}},
                        "planned_values": {"root_module": {"resources": [remote] if teardown else [remote, managed]}},
                        "prior_state": {"values": {"root_module": {"resources": [remote, managed] if teardown else [remote]}}},
                        "resource_changes": [remote | {"change": {"actions": ["no-op"]}},
                            managed | {"change": {"actions": ["delete"] if teardown else ["create"],
                                                   "before": managed["values"] if teardown else None,
                                                   "after": None if teardown else managed["values"]}}]}

            state(1, outputs, [])
            generate(cluster_plan(outputs), expected=1, environment=cluster_env)
            self.assertFalse(receipt.exists())
            state(1, outputs)
            generate(cluster_plan(outputs), expected=1, environment=cluster_env | {"DENIED_BACKUP_READ": "get-role-policy"})
            self.assertFalse(receipt.exists())
            generate(cluster_plan(outputs), environment=cluster_env)
            self.assertIn("workloads_sha256", json.loads(receipt.read_text())["infrastructure"]["backup_retention"])
            with patch.dict(reads["trove-dev-trove-db-backup"]["list-role-policies"], IsTruncated=True):
                backup_reads.write_text(json.dumps(reads))
                run(["apply", "fixture.tfplan"], expected=1, environment=cluster_env)
                self.assertNotIn("apply", calls.read_text().splitlines())
            backup_reads.write_text(json.dumps(reads))
            # Exercise setup's isolated backend directories and exact receipt with the real verifier.
            setup_env = cluster_env | {"SETUP_WORK": str(work), "TF_DATA_DIR": str(work / "data-aws-cluster")}
            saved = work / "bootstrap.tfplan"
            plan_file.write_text(json.dumps(cluster_plan(outputs)))
            command = [sys.executable, "-I", "-B", str(tools / "verify_aws_runtime_plan.py"), "--mode", "cluster",
                       "--configuration", str(cluster), "--infrastructure-data-dir", str(work / "data-aws"),
                       "--plan-file", str(saved), "--operator"]
            run(["plan", "plan", f"-out={saved}", "-target=helm_release.argocd", "-target=terraform_data.initial_revision"],
                environment=setup_env)
            digest = hashlib.sha256((work / "bootstrap.tfplan.trove-receipt").read_bytes()).hexdigest()
            calls.write_text("")
            run(["apply", "--approved-receipt-sha256", "0" * 64], expected=1, environment=setup_env)
            self.assertNotIn("apply", calls.read_text().splitlines())
            run(["apply", "--approved-receipt-sha256", digest], environment=setup_env)
            run(["apply", "--approved-receipt-sha256", digest], expected=1, environment=setup_env)
            self.assertEqual(calls.read_text().splitlines().count("apply"), 1)

            command = ["bash", str(account / "tofu-operator.sh"), str(cluster)]
            # Closing is an option of cluster plans and applies only.
            calls.write_text("")
            run(["--close-public-access", "output"], expected=1, environment=cluster_env)
            result = subprocess.run([*command[:-1], str(config), "--close-public-access", "plan", "-out=fixture.tfplan"],
                                    env=cluster_env, capture_output=True, text=True)
            self.assertEqual((result.returncode, calls.read_text()), (1, ""))
            plan_file.write_text(json.dumps(cluster_plan(outputs)))
            run(["--close-public-access", *plan_args], environment=cluster_env)
            run(["--close-public-access", *apply], environment=cluster_env)
            helm = "-target=helm_release.argocd"
            revision = "-target=terraform_data.initial_revision"
            infrastructure_peer = ["--infrastructure-data-dir", infrastructure_data]
            for targets in ([revision], [revision, helm], [helm, helm], [helm, revision, revision],
                            [helm, revision, "-target=kubernetes_manifest.root"], [helm, "-refresh-only"]):
                calls.write_text("")
                run(infrastructure_peer + plan_args + targets, expected=1, environment=setup_env)
                self.assertNotIn("plan", calls.read_text().splitlines())
            for targets in ([helm], [helm, revision]):
                run(infrastructure_peer + plan_args + targets, environment=setup_env)
                self.assertEqual(json.loads(receipt.read_text())["bootstrap_targets"],
                                 [target.removeprefix("-target=") for target in targets])
                run(infrastructure_peer + apply, environment=setup_env)
            expanded = cluster_plan(outputs)
            site_values = {"address": "terraform_data.site_values", "mode": "managed", "values": {"id": "fixture-site"}}
            expanded["planned_values"]["root_module"]["resources"].append(site_values)
            expanded["resource_changes"].append(site_values | {"change": {"actions": ["create"], "before": None,
                                                                           "after": site_values["values"]}})
            plan_file.write_text(json.dumps(expanded))
            run(infrastructure_peer + plan_args + [helm], expected=1, environment=setup_env)
            self.assertFalse(receipt.exists())
            expanding_drift = cluster_plan(outputs)
            expanding_drift["planned_values"]["root_module"]["resources"].append(site_values)
            expanding_drift["prior_state"]["values"]["root_module"]["resources"].append(site_values)
            expanding_drift["resource_changes"].append(site_values | {"change": {"actions": ["no-op"],
                                                                                  "before": site_values["values"],
                                                                                  "after": site_values["values"]}})
            expanding_drift["resource_drift"] = [site_values | {"change": {"actions": ["update"], "before": {"id": "prior-site"},
                                                                                "after": site_values["values"]}}]
            plan_file.write_text(json.dumps(expanding_drift))
            run(infrastructure_peer + plan_args + [helm], expected=1, environment=setup_env)
            self.assertFalse(receipt.exists())
            plan_file.write_text(json.dumps(cluster_plan(outputs)))
            generation = "fixture-generation"
            role_id = "AROA" + "1" * 17
            issuer = f"oidc.eks.{REGION}.amazonaws.com/id/EXAMPLE"
            role_name = validator.publisher_role_name("dev", generation, issuer)
            role_arn = f"arn:aws:iam::{ACCOUNT}:role/{role_name}"
            certificate_arn = f"arn:aws:secretsmanager:{REGION}:{ACCOUNT}:secret:tls-certificate-AbCd12"
            publisher_outputs = outputs | {"certificate_secret_arn": certificate_arn, "certificate_publisher_generation": generation,
                                           "certificate_publisher_role_id": role_id, "certificate_publisher_role_arn": role_arn}
            publisher_file = Path(directory) / "publisher-observations.json"
            publisher_file.write_text(json.dumps({
                "describe-cluster": {"cluster": {"arn": f"arn:aws:eks:{REGION}:{ACCOUNT}:cluster/trove-dev",
                    "endpoint": outputs["cluster_endpoint"], "identity": {"oidc": {"issuer": "https://" + issuer}}}},
                "get-role": {"Role": {"Arn": role_arn, "RoleName": role_name, "RoleId": role_id, "Path": "/",
                    "AssumeRolePolicyDocument": validator.publisher_trust(ACCOUNT, issuer),
                    "PermissionsBoundary": {"PermissionsBoundaryArn": f"arn:aws:iam::{ACCOUNT}:policy/trove-dev-boundary"}}},
                "list-role-policies": {"PolicyNames": ["certificate-publisher"], "IsTruncated": False},
                "list-attached-role-policies": {"AttachedPolicies": [], "IsTruncated": False},
                "get-role-policy": {"RoleName": role_name, "PolicyName": "certificate-publisher",
                    "PolicyDocument": validator.publisher_policy(certificate_arn, "dev", outputs["hostname"], generation)},
            }))
            publisher_env = cluster_env | {"PUBLISHER_OBSERVATIONS": str(publisher_file)}
            state(1, publisher_outputs)
            active = cluster_plan(publisher_outputs)
            active["variables"]["certificate_generation"] = {"value": generation}
            generate(active, environment=publisher_env)
            self.assertEqual(json.loads(receipt.read_text())["infrastructure"]["publisher"]["role_id"], role_id)
            calls.write_text("")
            run(["apply", "fixture.tfplan"], expected=1, environment=publisher_env | {"BAD_PUBLISHER_POLICY": "1"})
            self.assertNotIn("apply", calls.read_text().splitlines())
            state(1, outputs)
            generate(cluster_plan(outputs), environment=cluster_env)
            calls.write_text("")
            manifest = root / "argocd-apps/aws/root-app.yaml"
            manifest.write_text("changed")
            run(["apply", "fixture.tfplan"], expected=1, environment=cluster_env)
            manifest.write_text("fixture")
            self.assertNotIn("apply", calls.read_text().splitlines())
            state(2, outputs | {"runtime_access_fenced": True})
            run(["apply", "fixture.tfplan"], expected=1, environment=cluster_env)
            self.assertNotIn("apply", calls.read_text().splitlines())
            state(2, outputs)
            run(["apply", "fixture.tfplan"], expected=1, environment=cluster_env)
            self.assertNotIn("apply", calls.read_text().splitlines())
            state(3, outputs | {"cluster_endpoint": "https://replacement.example.org"})
            run(["apply", "fixture.tfplan"], expected=1, environment=cluster_env)
            self.assertNotIn("apply", calls.read_text().splitlines())
            state(4, outputs)
            generate(cluster_plan(outputs), environment=cluster_env)
            late_state = Path(directory) / "late-infra-state.json"
            late_state.write_text(json.dumps({"lineage": "fixture-lineage", "serial": 5,
                                             "outputs": {name: {"value": value} for name, value in
                                                         (outputs | {"runtime_access_fenced": True}).items()}}))
            late_env = cluster_env | {"LATE_INFRA_STATE": str(late_state),
                                      "STATE_READS": str(Path(directory) / "state-read")}
            calls.write_text("")
            run(["apply", "fixture.tfplan"], expected=1, environment=late_env)
            self.assertNotIn("apply", calls.read_text().splitlines())
            # The receipt was consumed before the final check, so it cannot be replayed.
            run(["apply", "fixture.tfplan"], expected=1, environment=cluster_env)
            generate(cluster_plan(outputs), environment=cluster_env)
            run(["apply", "fixture.tfplan"], environment=cluster_env)
            self.assertIn("apply", calls.read_text().splitlines())

            del cluster_env["BACKUP_READS"]
            del setup_env["BACKUP_READS"]
            fenced = outputs | {"runtime_access_fenced": True}
            teardown = cluster_plan(fenced, teardown=True)
            nested = {"address": validator.INFERENCE_TEAMS, "mode": "managed", "values": {"id": "teams"}}
            teardown["variables"]["inference_provider"]["value"] = {"model": "fixture"}
            # Interrupted bootstrap has only the targeted Helm release in the actual cluster state.
            cluster_state_file.write_text(json.dumps(nonempty))
            plan_file.write_text(json.dumps(teardown))
            state(5, fenced)
            destroy = ["--cluster-teardown"] + infrastructure_peer
            destroy_plan = destroy + ["plan", "-destroy", "-out=fixture.tfplan"]
            run(destroy_plan, environment=setup_env)
            issuance = json.loads(receipt.read_text())
            self.assertEqual(issuance["operator"]["backend"]["data_directory"], cluster_data)
            self.assertEqual(issuance["infrastructure"]["backend"]["data_directory"], infrastructure_data)
            alternate = work / "alternate-infrastructure"
            shutil.copytree(infrastructure_data, alternate)
            calls.write_text("")
            run(["--cluster-teardown", "--infrastructure-data-dir", str(alternate)] + apply,
                expected=1, environment=env | {"TF_DATA_DIR": cluster_data})
            late_cluster.write_text(json.dumps(nonempty | {"serial": 8}))
            cluster_reads.unlink(missing_ok=True)
            run(destroy + apply, expected=1, environment=setup_env | {
                "LATE_CLUSTER_STATE": str(late_cluster), "CLUSTER_READS": str(cluster_reads)})
            self.assertTrue(cluster_reads.exists())
            self.assertFalse(receipt.exists())
            self.assertNotIn("apply", calls.read_text().splitlines())
            run(destroy_plan, environment=setup_env)
            # A new infrastructure serial alone invalidates the final teardown read.
            late_state.write_text(json.dumps(json.loads(state_file.read_text()) | {"serial": 6}))
            state_reads = work / "teardown-state-reads"
            calls.write_text("")
            run(destroy + apply, expected=1, environment=setup_env | {
                "LATE_INFRA_STATE": str(late_state), "STATE_READS": str(state_reads)})
            self.assertTrue(state_reads.exists())
            self.assertFalse(receipt.exists())
            self.assertNotIn("apply", calls.read_text().splitlines())
            run(destroy_plan, environment=setup_env)
            run(destroy + apply, environment=setup_env)

            teardown["prior_state"]["values"]["root_module"]["child_modules"] = [
                {"address": "module.inference_provider", "resources": [nested]}]
            teardown["resource_changes"].append(nested | {"change": {"actions": ["delete"], "before": nested["values"], "after": None}})
            plan_file.write_text(json.dumps(teardown))
            run(["plan", "-out=fixture.tfplan"], expected=1, environment=cluster_env)
            run(["--cluster-teardown", "plan", "-destroy", "-out=fixture.tfplan"], environment=cluster_env)
            run(["apply", "fixture.tfplan"], expected=1, environment=cluster_env)
            calls.write_text("")
            run(["--cluster-teardown", "apply", "fixture.tfplan"], expected=1,
                environment=cluster_env | {"REORDER_BUCKET": BUCKET_OUTPUTS["backup_bucket"]})
            self.assertNotIn("apply", calls.read_text().splitlines())
            run(["--cluster-teardown", "apply", "fixture.tfplan"], environment=cluster_env)
            run(["--cluster-teardown", "apply", "fixture.tfplan"], expected=1, environment=cluster_env)


if __name__ == "__main__":
    unittest.main()
