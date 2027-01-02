# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Validate the saved AWS infrastructure plan without printing plan values."""

import argparse
import base64
from contextlib import ExitStack
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import stat
import subprocess
import sys
import tempfile

# The operator uses Python isolated mode. Load only the checked-out sibling
# module, without inheriting PYTHONPATH or the caller's working directory.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import archive_generation
from certificate_publisher_identity import (GENERATION_PATTERN, ROLE_ID_PATTERN, issuer_name, publisher_policy,
                                            publisher_role_name, publisher_trust, retained_policy, verify_identity, verify_retained_policy,
                                            verify_workload_identity, workload_trust)


PERSISTENT_RESOURCES = {
    f"{kind}.{name}"
    for kind in (
        "aws_s3_bucket", "aws_s3_bucket_public_access_block",
        "aws_s3_bucket_server_side_encryption_configuration", "aws_s3_bucket_policy",
    )
    for name in ("artifacts", "backups")
} | {
    "aws_s3_bucket_versioning.backups",
    "aws_s3_bucket_lifecycle_configuration.backups",
    "aws_secretsmanager_secret.deployment",
    "aws_secretsmanager_secret.inference_provider_key",
}
DEPLOYMENT_SECRETS = {
    "server-db-credentials", "server-runtime-db-credentials", "server-cleanup-db-credentials",
    "keycloak-db-credentials", "keycloak-admin-credentials", "server-credentials",
    "source-identity-keyring", "identity-provider-credentials", "inference-keyring", "directory-credentials",
}
PERSISTENT_INSTANCES = (PERSISTENT_RESOURCES - {"aws_secretsmanager_secret.deployment"}) | {
    f'aws_secretsmanager_secret.deployment["{name}"]' for name in DEPLOYMENT_SECRETS
}


# Explicit instance addresses of the replaceable runtime. Existing counted and
# keyed resources keep their original indices and keys through a rebuild.
RUNTIME_SINGLETONS = {
    "aws_iam_role.deploy_function", "aws_cloudwatch_log_group.deploy_function", "aws_iam_role_policy.deploy_function",
    "aws_security_group.deploy_function", "aws_vpc_security_group_egress_rule.deploy_function",
    "aws_vpc_security_group_ingress_rule.api_from_deploy_function", "aws_lambda_function.deploy",
    "aws_eks_access_entry.deploy_function", "aws_route53_record.hostname", "aws_iam_role.cluster",
    "aws_iam_role_policy_attachment.cluster", "aws_cloudwatch_log_group.cluster", "aws_eks_cluster.this",
    "aws_iam_openid_connect_provider.cluster", "aws_eks_access_entry.provisioning",
    "aws_eks_access_policy_association.provisioning", "aws_iam_role.node", "aws_launch_template.nodes",
    "aws_eks_node_group.this", "aws_vpc.this", "aws_internet_gateway.this", "aws_route_table.public",
    "aws_eip.nat", "aws_nat_gateway.this", "aws_route_table.private", "aws_security_group.endpoints",
    "aws_vpc_security_group_ingress_rule.endpoints",
}
RUNTIME_COUNTED = {
    "aws_iam_role.session_manager": 1, "aws_iam_role_policy_attachment.session_manager": 1,
    "aws_iam_instance_profile.session_manager": 1, "aws_security_group.session_manager": 1,
    "aws_vpc_security_group_egress_rule.session_manager": 1, "aws_vpc_security_group_ingress_rule.api_from_session_manager": 1,
    "aws_instance.session_manager": 1, "aws_subnet.public": 2, "aws_subnet.private": 2,
    "aws_route_table_association.public": 2, "aws_route_table_association.private": 2, "aws_eip.load_balancer": 2,
}
RUNTIME_KEYED = {
    "aws_iam_role_policy_attachment.node": {"AmazonEKSWorkerNodePolicy", "AmazonEC2ContainerRegistryPullOnly"},
    "aws_eks_addon.before_nodes": {"vpc-cni", "kube-proxy"},
    "aws_eks_addon.after_nodes": {"coredns", "aws-ebs-csi-driver"},
    "aws_vpc_endpoint.interface": {"s3", "sts", "secretsmanager"},
    "aws_iam_role.workload": {"vpc-cni", "ebs-csi", "load-balancer-controller", "server", "secret-reader",
                              "cert-manager", "trove-db-backup", "keycloak-db-backup", "artifact-backup",
                              "artifact-cleanup", "backup-alert", "database-operator", "trove-db-side-restore"},
    "aws_iam_role_policy_attachment.workload": {"vpc-cni/AmazonEKS_CNI_Policy", "ebs-csi/service-role/AmazonEBSCSIDriverPolicy"},
    "aws_iam_role_policy.workload": {"load-balancer-controller", "server", "secret-reader", "cert-manager",
                                     "trove-db-backup", "keycloak-db-backup", "artifact-backup", "artifact-cleanup", "backup-alert",
                                     "database-operator", "trove-db-side-restore"},
}
RUNTIME_RESOURCES = RUNTIME_SINGLETONS | set(RUNTIME_COUNTED) | set(RUNTIME_KEYED)
RUNTIME_INSTANCES = RUNTIME_SINGLETONS | {
    f"{address}[{index}]" for address, count in RUNTIME_COUNTED.items() for index in range(count)
} | {
    f"{address}[{json.dumps(key)}]" for address, keys in RUNTIME_KEYED.items() for key in keys
}
FENCED_ACCESS = {"aws_route53_record.hostname", "aws_eks_access_entry.deploy_function"}
BUCKET_POLICIES = {"aws_s3_bucket_policy.artifacts", "aws_s3_bucket_policy.backups"}
PERSISTENT_BUCKETS = {"artifacts": "artifact_bucket", "backups": "backup_bucket"}
CERTIFICATE_RUNTIME = {
    'aws_iam_role.workload["certificate-publisher"]',
    'aws_iam_role_policy.workload["certificate-publisher"]',
}
RUNTIME_INSTANCES |= CERTIFICATE_RUNTIME
# The second budget stage deletes these resources, see aws/account/spend_limit.py. A plan that creates one again must
# know these arguments. Every other value it knows must match too.
SPEND_LIMIT_REMOVALS = {
    "aws_nat_gateway.this": {"connectivity_type", "subnet_id", "tags_all"},
    **dict.fromkeys(("aws_eip.nat", "aws_eip.load_balancer[0]", "aws_eip.load_balancer[1]"), {"domain", "tags_all"}),
    **dict.fromkeys((f'aws_vpc_endpoint.interface["{service}"]' for service in ("s3", "sts", "secretsmanager")),
                    {"private_dns_enabled", "security_group_ids", "service_name", "subnet_ids", "tags_all", "vpc_endpoint_type", "vpc_id"}),
}
SPEND_LIMIT_REMOVALS['aws_vpc_endpoint.interface["s3"]'] = SPEND_LIMIT_REMOVALS['aws_vpc_endpoint.interface["s3"]'] | {"policy"}
SESSION_MANAGER = {f"{address}[0]" for address in RUNTIME_COUNTED if "session_manager" in address}
CLUSTER_ROOT_INSTANCES = {
    "helm_release.argocd", "kubernetes_manifest.project", "kubernetes_manifest.root",
    "terraform_data.initial_revision", "terraform_data.site_values",
    "kubernetes_role_v1.deployment", "kubernetes_role_binding_v1.deployment",
}
INFERENCE_TEAMS = "module.inference_provider.terraform_data.teams[0]"
CLUSTER_DATA = {"data.terraform_remote_state.infrastructure", "data.aws_eks_cluster.this"}
CERTIFICATE_CLUSTER_INSTANCES = {
    "terraform_data.certificate_activation[0]", "terraform_data.certificate_activation_refresh",
}
CERTIFICATE_CLUSTER_DATA = {
    "data.aws_secretsmanager_secret.certificate[0]", "data.aws_secretsmanager_secret.certificate_at_activation[0]",
    "data.aws_iam_role.certificate_at_activation[0]",
    'data.kubernetes_resource.certificate_candidate["root"]',
    'data.kubernetes_resource.certificate_candidate["infrastructure"]',
    'data.kubernetes_resource.certificate_candidate["publisher"]',
    'data.kubernetes_resource.certificate_candidate["service_account"]',
}


def expected_runtime(plan, *, fenced):
    api_access = plan["variables"]["api_access"]["value"]
    if api_access not in ("development", "production"):
        raise ValueError("The runtime access setting is unknown.")
    expected = RUNTIME_INSTANCES - (SESSION_MANAGER if api_access == "development" else set())
    if not certificate_persistence_enabled(plan):
        expected -= CERTIFICATE_RUNTIME
    return expected - FENCED_ACCESS if fenced else expected


def certificate_persistence_enabled(plan):
    variables = plan["variables"]
    # The pre-wiring configuration has no certificate store input or publisher.
    # Once that input is declared, trusted environments require the exact ARN.
    if "certificate_secret_arn" not in variables:
        if "certificate_publisher_generation" in variables:
            raise ValueError("Certificate publisher generation requires an exact environment store.")
        return False
    arn = variables["certificate_secret_arn"]["value"]
    generation = variables.get("certificate_publisher_generation", {}).get("value")
    if variables["environment"]["value"] == "tlsrehearsal":
        if arn is not None or generation is not None:
            raise ValueError("Certificate publisher setup must be absent in TLS rehearsal.")
        return False
    region = variables["region"]["value"]
    account = plan["planned_values"]["outputs"]["account_id"]["value"]
    if not isinstance(arn, str) or not re.fullmatch(
            rf"arn:aws:secretsmanager:{re.escape(region)}:{re.escape(account)}:secret:tls-certificate-[A-Za-z0-9]{{6}}", arn):
        raise ValueError("Certificate publisher setup requires the exact environment certificate store ARN.")
    if not isinstance(generation, str) or not re.fullmatch(GENERATION_PATTERN, generation) or generation.lower() == "disabled":
        raise ValueError("Certificate publisher setup requires an independently allocated generation.")
    return True


def verify_certificate_publisher_plan(plan, planned, prior, changes, *, enabled):
    outputs = plan["planned_values"]["outputs"]
    generation = plan["variables"]["certificate_publisher_generation"]["value"]
    if outputs.get("certificate_publisher_generation", {}).get("value") != generation:
        raise ValueError("The planned publisher generation does not match the independently allocated generation.")
    store_address = "data.aws_secretsmanager_secret.certificate[0]"
    environment = plan["variables"]["environment"]["value"]
    arn = plan["variables"]["certificate_secret_arn"]["value"]
    store = with_known_data(plan, planned).get(store_address, {}).get("values", {})
    if (changes.get(store_address, {}).get("actions", ["no-op"]) != ["no-op"]
            or store.get("arn") != arn or not isinstance(store.get("tags"), dict)):
        raise ValueError("The exact certificate store metadata must be known during planning.")
    store_policy = json.loads(store.get("policy") or "null")
    closed = retained_policy(arn, environment)
    role_address = 'aws_iam_role.workload["certificate-publisher"]'
    applied_role_id = plan["output_changes"].get("certificate_publisher_role_id", {}).get("before")
    if not enabled:
        if store_policy != closed:
            raise ValueError("Runtime removal requires the independent provisioning-only certificate fence.")
        if role_address in prior:
            identity = prior[role_address]["values"]
            change = changes.get(role_address, {})
            # A removal that stopped has already cleared the output. The state still identifies the role that is left,
            # and the operator compares it with the live role.
            if (applied_role_id is None and plan["output_changes"]["runtime_enabled"].get("before") is False and
                    not any(resource["address"] == role_address for resource in plan.get("resource_drift", []))):
                applied_role_id = identity.get("unique_id")
            if (not re.fullmatch(ROLE_ID_PATTERN, applied_role_id or "") or identity.get("unique_id") != applied_role_id
                    or change.get("actions") != ["delete"] or change.get("before") != identity):
                raise ValueError("Removing an existing publisher identity requires separate fenced reconciliation.")
        elif applied_role_id is not None or role_address in changes:
            raise ValueError("Removing an existing publisher identity requires separate fenced reconciliation.")
        return
    policy_address = 'aws_iam_role_policy.workload["certificate-publisher"]'
    identity = planned[role_address]["values"]
    policy = planned[policy_address]["values"]
    hostname = outputs["hostname"]["value"]
    try:
        if json.loads(policy["policy"]) != publisher_policy(arn, environment, hostname, generation):
            raise ValueError
    except (KeyError, TypeError, ValueError):
        raise ValueError("The planned certificate publisher policy differs from its exact generation and store.") from None
    # A new EKS issuer and role ID are assigned on apply. An existing runtime
    # must retain the exact identity; a newly created role is verified at bootstrap.
    # prior_state is refreshed, so only output_changes.before identifies the
    # role recorded by the last apply. A missing or different ID needs reconciliation.
    if role_address not in prior:
        if (applied_role_id is not None or changes.get(role_address, {}).get("actions") != ["create"]
                or changes[role_address].get("before") is not None):
            raise ValueError("Changing an existing publisher identity requires separate fenced reconciliation.")
        if store_policy != closed:
            raise ValueError("A new publisher requires the independently retained provisioning-only certificate fence.")
        if store["tags"].get("ActiveGeneration") == generation:
            raise ValueError("A new publisher cannot reuse the already registered generation.")
        # The end of a registration removes its tag, but the outputs still name the generation of the removed runtime.
        if (plan["output_changes"]["runtime_enabled"].get("before") is False and
                plan["output_changes"].get("certificate_publisher_generation", {}).get("before") == generation):
            raise ValueError("A new publisher cannot reuse the generation of the removed runtime.")
    else:
        if (changes.get(role_address, {}).get("actions", ["no-op"]) != ["no-op"]
                or identity != prior[role_address]["values"]
                or not applied_role_id or identity.get("unique_id") != applied_role_id):
            raise ValueError("Changing an existing publisher identity requires separate fenced reconciliation.")
        issuer = issuer_name(plan["variables"]["region"]["value"],
                             planned["aws_eks_cluster.this"]["values"]["identity"][0]["oidc"][0]["issuer"])
        name = publisher_role_name(environment, generation, issuer)
        account = arn.split(":")[4]
        role_id = identity.get("unique_id")
        if (identity.get("name") != name or not re.fullmatch(ROLE_ID_PATTERN, role_id or "")
                or identity.get("permissions_boundary") != f"arn:aws:iam::{account}:policy/trove-{environment}-boundary"
                or policy.get("role") != name or policy.get("name") != "certificate-publisher"
                or identity.get("arn") != f"arn:aws:iam::{account}:role/{name}"
                or json.loads(identity.get("assume_role_policy") or "null") != publisher_trust(account, issuer)
                or outputs.get("certificate_publisher_role_arn", {}).get("value") != identity.get("arn")
                or outputs.get("certificate_publisher_role_id", {}).get("value") != role_id
                or store_policy not in (closed, retained_policy(arn, environment, role_id))):
            raise ValueError("The existing certificate publisher does not match the generation and EKS issuer.")


def root_resources(values, *, inference=False):
    root = values.get("root_module", {})
    resources = root.get("resources", [])
    if any(resource["address"].startswith("module.") for resource in resources):
        raise ValueError("The AWS plan contains a misplaced nested resource.")
    children = root.get("child_modules", [])
    if children:
        if not inference or len(children) != 1 or children[0]["address"] != "module.inference_provider":
            raise ValueError("The AWS runtime plan contains unexpected nested modules.")
        child = children[0]
        nested = child.get("resources", [])
        if (child.get("child_modules") or len(nested) != 1 or nested[0]["address"] != INFERENCE_TEAMS or
                nested[0]["mode"] != "managed"):
            raise ValueError("The AWS cluster plan contains unexpected nested resource instances.")
        resources = resources + nested
    indexed = {resource["address"]: resource for resource in resources}
    if len(indexed) != len(resources):
        raise ValueError("The AWS plan contains ambiguous resource instances.")
    return indexed


def managed_addresses(resources):
    return {address for address, resource in resources.items() if resource["mode"] == "managed"}


def with_known_data(plan, planned):
    # OpenTofu records completed plan-time data reads in prior_state, even
    # during initial provisioning. Deferred reads appear in resource_changes.
    prior = root_resources((plan.get("prior_state") or {}).get("values", {}))
    return {address: resource for address, resource in prior.items() if resource["mode"] == "data"} | planned


def refreshes_only(plan):
    """Whether this is a refresh-only plan.

    OpenTofu 1.13.9 writes neither resource changes nor planned resources for one. An ordinary infrastructure plan has
    both, because it keeps the persistent resources, so any other combination is an incomplete plan.
    """
    changes, planned = plan.get("resource_changes"), root_resources(plan["planned_values"])
    if bool(changes) != bool(planned):
        raise ValueError("The plan is neither a complete ordinary plan nor a refresh-only plan.")
    return not changes


def planned_resources(plan):
    """The resources that the state holds after the plan. A refresh-only plan records the refreshed prior state."""
    if not refreshes_only(plan):
        return root_resources(plan["planned_values"])
    prior = root_resources((plan.get("prior_state") or {}).get("values", {}))
    return {address: resource for address, resource in prior.items() if resource["mode"] == "managed"}


def runtime_flag(plan, name):
    """A planned boolean variable. OpenTofu records a value from the command line or environment as its text."""
    value = plan["variables"][name]["value"]
    if type(value) is str:
        value = {"true": True, "false": False}.get(value)
    if type(value) is not bool:
        raise ValueError(f"The {name} variable must be true or false.")
    return value


def verify_retained_inventory(prior, planned, by_address, drift, *, refresh_only, changing_fence=False):
    for resources in (prior, planned):
        managed = managed_addresses(resources)
        if managed & PERSISTENT_INSTANCES != PERSISTENT_INSTANCES or not managed <= PERSISTENT_INSTANCES | RUNTIME_INSTANCES:
            raise ValueError("The fenced plan must retain exactly the existing persistent resource inventory and known runtime resources.")
    for address in sorted(PERSISTENT_INSTANCES - (BUCKET_POLICIES if changing_fence else set())):
        # A refresh-only plan has no changes. The drift below shows what it would record.
        if not refresh_only:
            change = by_address.get(address, {})
            if (change.get("actions") != ["no-op"] or change.get("before") is None or
                    change.get("before") != change.get("after") or
                    prior[address]["values"] != planned[address]["values"]):
                raise ValueError(f"The fenced plan cannot add, remove or change {address}.")
    for resource in drift:
        address = resource["address"]
        if address in PERSISTENT_INSTANCES:
            raise ValueError("The fenced plan requires the persistent resources to be free of drift.")
        if resource.get("mode") == "managed" and address not in RUNTIME_INSTANCES:
            raise ValueError(f"The fenced plan contains drift on an unknown resource: {address}.")


def verify_fenced_document(document, name, bucket, provisioning, *, fenced=True, legacy=False):
    # IAM serializes a single action, resource or condition value as either a
    # string or an array. Require precisely the existing denies in either form.
    def normalize(value):
        if isinstance(value, str):
            return {value}
        if isinstance(value, list) and all(isinstance(item, str) for item in value) and len(set(value)) == len(value):
            return set(value)
        raise ValueError

    object_arn = f"{bucket}/*"
    if name == "artifacts":
        expected = {
            "VersioningByProvisioningRoleOnly": ({"s3:PutBucketVersioning"}, {bucket}, "ArnNotEquals", "aws:PrincipalArn", provisioning),
            "WritesByProvisioningRoleOnlyWhileFenced": ({"s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:DeleteObjectVersion"},
                                                         {object_arn}, "ArnNotEquals", "aws:PrincipalArn", provisioning),
        }
    else:
        expected = {
            "WritesByBackupRolesOnly": ({"s3:PutObject", "s3:AbortMultipartUpload"},
                                         {object_arn}, "ArnNotEquals", "aws:PrincipalArn", provisioning),
            "VersionDeletionByProvisioningRoleOnly": ({"s3:DeleteObject", "s3:DeleteObjectVersion"}, {object_arn}, "ArnNotEquals", "aws:PrincipalArn", provisioning),
        }
        if legacy:
            expected["WritesByBackupRolesOnly"][0].add("s3:DeleteObject")
            expected["VersionDeletionByProvisioningRoleOnly"][0].remove("s3:DeleteObject")
    if not fenced:
        if name == "artifacts":
            expected.pop("WritesByProvisioningRoleOnlyWhileFenced")
        else:
            actions, resources, test, variable, _ = expected["WritesByBackupRolesOnly"]
            expected["WritesByBackupRolesOnly"] = (actions, resources, test, variable, [provisioning] + [
                provisioning.removesuffix("deployer") + role for role in ("trove-db-backup", "keycloak-db-backup", "artifact-backup")])
    expected["TransportSecurity"] = ({"s3:*"}, {bucket, object_arn}, "Bool", "aws:SecureTransport", "false")
    statements = document.get("Statement")
    try:
        if (set(document) != {"Version", "Statement"} or
                document.get("Version") != "2012-10-17" or not isinstance(statements, list) or len(statements) != len(expected)):
            raise ValueError
        for statement in statements:
            actions, resources, test, variable, value = expected.pop(statement["Sid"])
            if (set(statement) != {"Sid", "Effect", "Action", "Resource", "Principal", "Condition"} or
                    statement["Effect"] != "Deny" or statement["Principal"] != "*" or
                    normalize(statement["Action"]) != actions or normalize(statement["Resource"]) != resources or
                    set(statement["Condition"]) != {test} or
                    set(statement["Condition"][test]) != {variable} or
                    normalize(statement["Condition"][test][variable]) != normalize(value)):
                raise ValueError
        if expected:
            raise ValueError
    except (AttributeError, KeyError, TypeError, ValueError):
        if fenced:
            raise ValueError(f"The {name} fence does not contain the exact provisioning-only write and existing security denies.") from None
        raise ValueError(f"The {name} policy does not contain the exact reopened access and existing security denies.") from None


def verify_bucket_fences(plan, planned, by_address, *, readback, transition_prior=None, opening=False):
    planned = with_known_data(plan, planned)
    caller_address = "data.aws_caller_identity.current"
    if by_address.get(caller_address, {}).get("actions") == ["read"]:
        raise ValueError("The AWS caller identity read is deferred to apply.")
    account = planned[caller_address]["values"]["account_id"]
    environment = plan["variables"]["environment"]["value"]
    if (not isinstance(account, str) or not re.fullmatch(r"[0-9]{12}", account) or
            plan["planned_values"]["outputs"]["account_id"]["value"] != account or
            not isinstance(environment, str) or not re.fullmatch(r"[a-z][a-z0-9]{1,15}", environment)):
        raise ValueError("The AWS account and environment must identify the provisioning role.")
    provisioning = f"arn:aws:iam::{account}:role/trove-{environment}-deployer"
    for name in PERSISTENT_BUCKETS:
        live_address = f'data.aws_s3_bucket_policy.runtime_fence["{name}"]'
        intended_address = f"data.aws_iam_policy_document.{name}"
        bucket_address = f"aws_s3_bucket.{name}"
        policy_address = f"aws_s3_bucket_policy.{name}"
        necessary = [bucket_address, policy_address, intended_address]
        if readback:
            necessary.append(live_address)
        if any(address not in planned for address in necessary):
            raise ValueError(f"The {name} fence requires the existing bucket and known policy documents.")
        bucket = planned[bucket_address]["values"].get("id")
        bucket_arn = planned[bucket_address]["values"].get("arn")
        policy = planned[policy_address]["values"]
        if not isinstance(bucket, str) or not bucket or bucket_arn != f"arn:aws:s3:::{bucket}" or policy.get("bucket") != bucket:
            raise ValueError(f"The {name} fence does not identify the existing bucket.")
        policy_addresses = [intended_address, policy_address]
        values = [planned[intended_address]["values"].get("json"), policy.get("policy")]
        if readback:
            policy_addresses.append(live_address)
            live = planned[live_address]["values"]
            if live.get("bucket") != bucket:
                raise ValueError(f"The {name} fence readback does not identify the existing bucket.")
            values.append(live.get("policy"))
        for address in policy_addresses:
            change = by_address.get(address, {})
            unknown = change.get("after_unknown", {})
            if ("read" in change.get("actions", []) or unknown is True or
                    isinstance(unknown, dict) and any(unknown.get(key) for key in ("bucket", "policy", "json"))):
                raise ValueError(f"The {name} fence verification is deferred to apply.")
        try:
            documents = [strict_json(value) for value in values]
        except (TypeError, ValueError):
            raise ValueError(f"The {name} fence policy is missing or unknown.") from None
        if not all(isinstance(document, dict) and document == documents[0] for document in documents):
            raise ValueError(f"The {name} fence must already be applied to the existing bucket.")
        verify_fenced_document(documents[0], name, bucket_arn, provisioning, fenced=not opening)
        if transition_prior is not None:
            previous = transition_prior[policy_address]["values"]
            change = by_address.get(policy_address, {})
            if (change.get("actions") != ["update"] or change.get("before") != previous or
                    change.get("after") != policy or
                    {key: value for key, value in previous.items() if key != "policy"} !=
                    {key: value for key, value in policy.items() if key != "policy"}):
                raise ValueError(f"Changing the fence may only update the {name} bucket policy document in place.")
            verify_fenced_document(strict_json(previous["policy"]), name, bucket_arn, provisioning, fenced=opening)


def verify_reopened_access(plan, prior, planned):
    dns = planned["aws_route53_record.hostname"]["values"]
    outputs = plan["output_changes"]
    hostname = outputs["hostname"]["before"]
    zone = outputs["hosted_zone_id"]["before"]
    addresses = [prior[f"aws_eip.load_balancer[{index}]"]["values"]["public_ip"] for index in range(2)]
    if (not hostname or not zone or not all(addresses) or
            outputs["hostname"]["after"] != hostname or outputs["hosted_zone_id"]["after"] != zone or
            dns.get("name") != hostname or dns.get("zone_id") != zone or dns.get("type") != "A" or
            dns.get("ttl") != 300 or set(dns.get("records") or []) != set(addresses)):
        raise ValueError("Reopening may only restore the existing hostname to the load balancer addresses of the fenced runtime.")
    entry = planned["aws_eks_access_entry.deploy_function"]["values"]
    cluster = prior["aws_eks_cluster.this"]["values"]["name"]
    role = prior["aws_iam_role.deploy_function"]["values"]["arn"]
    if (not cluster or not role or entry.get("cluster_name") != cluster or entry.get("principal_arn") != role or
            entry.get("type") != "STANDARD" or entry.get("kubernetes_groups") != ["trove-deployment"]):
        raise ValueError("Reopening may only restore the deployment function's existing cluster access.")


def verify_recovery_policy(plan, before, flags, *, refresh_only, policy_change, desired_policy, prior):
    change = plan["output_changes"]["recovery_policy"]
    policy = plan["planned_values"]["outputs"]["recovery_policy"]["value"]
    if (change.get("after_unknown") is not False or change["after"] != policy or
            plan["variables"]["recovery_policy"]["value"] != policy):
        raise ValueError("The planned recovery policy is unknown or inconsistent.")
    environment = plan["variables"]["environment"]["value"]
    if (not isinstance(policy, dict) or set(policy) != {"mode", "window_days"} or not (
            policy["mode"] == "bounded" and type(policy["window_days"]) is int and policy["window_days"] > 0 or
            policy["mode"] == "disposable" and environment == "dev" and policy["window_days"] is None)):
        raise ValueError("The planned recovery policy is invalid.")
    if desired_policy == {"mode": "disposable"}:
        desired_policy = {"mode": "disposable", "window_days": None}
    if policy_change and (desired_policy is None or digest_json(desired_policy) != digest_json(policy)):
        raise ValueError("A recovery policy change requires an explicit matching desired policy.")
    previous = change["before"]
    if previous == policy:
        if policy_change:
            raise ValueError("A recovery policy change plan must change the applied policy.")
        return
    initial = not managed_addresses(prior) and all(value is None for value in before.values())
    if (not refresh_only and initial and flags == {"runtime_enabled": True, "runtime_access_fenced": False}
            and previous is None and not policy_change):
        return
    if (not policy_change or refresh_only or before != flags or
            flags != {"runtime_enabled": True, "runtime_access_fenced": False}):
        raise ValueError("The recovery policy cannot change during refresh, runtime transitions or ordinary setup. Review a separate policy-change plan.")
    if previous is None:
        raise ValueError("A recovery policy change requires a known applied policy.")
    if (any(resource["mode"] == "managed" and
            (resource["change"]["actions"] != ["no-op"] or resource.get("previous_address") or resource["change"].get("importing") or
             resource["change"].get("before") != resource["change"].get("after"))
            for resource in plan.get("resource_changes", [])) or
            any(resource.get("mode") == "managed" for resource in plan.get("resource_drift", [])) or
            any(name not in ("recovery_policy", "archive_generation") and not unchanged_output(change)
                for name, change in plan["output_changes"].items())):
        raise ValueError("A recovery policy change must be reviewed separately from other infrastructure changes.")


def unchanged_output(change):
    return (change.get("before") == change.get("after") and change.get("after_unknown") is False and
            change.get("actions", ["no-op"]) == ["no-op"])


def verify_initial_fence(plan, prior, planned, resource_changes, by_address, drift):
    verify_retained_inventory(prior, planned, by_address, drift, refresh_only=False, changing_fence=True)
    expected = expected_runtime(plan, fenced=False) | PERSISTENT_INSTANCES
    if managed_addresses(prior) != expected or managed_addresses(planned) != expected - FENCED_ACCESS:
        raise ValueError("Initial fencing requires the complete open runtime and may only remove its access resources.")
    if any(resource.get("mode") == "managed" for resource in drift):
        raise ValueError("Initial fencing requires the managed inventory to be free of drift.")
    managed = {resource["address"] for resource in resource_changes if resource["mode"] == "managed"}
    if managed != expected:
        raise ValueError("Initial fencing requires changes for the complete managed inventory.")
    for resource in resource_changes:
        if resource["mode"] != "managed":
            continue
        address = resource["address"]
        change = resource["change"]
        if resource.get("previous_address") or change.get("importing"):
            raise ValueError("Initial fencing may not move or adopt managed resources.")
        if address in FENCED_ACCESS:
            if change["actions"] != ["delete"] or change.get("before") != prior[address]["values"] or change.get("after") is not None:
                raise ValueError("Initial fencing may only delete the DNS record and deployment access entry.")
        elif address not in BUCKET_POLICIES:
            if (change["actions"] != ["no-op"] or change.get("before") != change.get("after") or
                    prior[address]["values"] != planned[address]["values"]):
                raise ValueError("Initial fencing may only change the two access resources and two bucket policies.")
    if any(name != "runtime_access_fenced" and not unchanged_output(change)
           for name, change in plan["output_changes"].items()):
        raise ValueError("Initial fencing may not change unrelated infrastructure outputs.")
    verify_bucket_fences(plan, planned, by_address, readback=False, transition_prior=prior)


BACKUP_LIFECYCLE = "aws_s3_bucket_lifecycle_configuration.backups"
BACKUP_BUCKET = "aws_s3_bucket.backups"
BACKUP_POLICY = "aws_s3_bucket_policy.backups"
BACKUP_VERSIONING = "aws_s3_bucket_versioning.backups"
DATABASE_POLICIES = {f'aws_iam_role_policy.workload["{cluster}-backup"]': cluster
                     for cluster in ("trove-db", "keycloak-db")}


def has_unknown(value):
    if isinstance(value, dict):
        return any(map(has_unknown, value.values()))
    if isinstance(value, list):
        return any(map(has_unknown, value))
    return value is not False


def keeps_configuration(after, before, unknown):
    """Whether every value that the plan knows equals the applied one. The provider reads unset arguments back as empty."""
    if unknown is True:
        return True
    if isinstance(after, dict) and isinstance(before, dict):
        nested = unknown if isinstance(unknown, dict) else {}
        return all(keeps_configuration(after.get(name), before.get(name), nested.get(name)) for name in after.keys() | before.keys())
    if isinstance(after, list) and isinstance(before, list) and len(after) == len(before):
        nested = unknown if isinstance(unknown, list) else [False] * len(after)
        return len(nested) == len(after) and all(map(keeps_configuration, after, before, nested))
    empty = (None, "", [], {})
    return after == before or after in empty and before in empty


def restores_spend_limit_removal(lost, prior, by_address):
    """Whether the plan creates a resource that the spend limit deleted again, with the configuration last applied."""
    address = lost["address"]
    change = by_address.get(address, {})
    before, after, unknown = lost["change"].get("before"), change.get("after"), change.get("after_unknown")
    if (address not in SPEND_LIMIT_REMOVALS or address in prior or lost["change"]["actions"] != ["delete"] or
            change.get("actions") != ["create"] or change.get("before") is not None or
            any(not isinstance(value, dict) for value in (before, after, unknown)) or
            any(after.get(name) is None or has_unknown(unknown.get(name, False)) for name in SPEND_LIMIT_REMOVALS[address])):
        return False
    # The address of the gateway is unknown only while the plan creates that address again too.
    if (address == "aws_nat_gateway.this" and unknown.get("allocation_id") is True and
            by_address.get("aws_eip.nat", {}).get("actions") != ["create"]):
        return False
    return keeps_configuration(after, before, unknown)


def verify_backup_rules(rules, *, legacy=False):
    # The provider serializes absent optional blocks as empty arrays and
    # unset optional attributes as null. An empty filter covers every key.
    abort = [{"days_after_initiation": 7}]
    expected = {"abort-incomplete-uploads": {"abort_incomplete_multipart_upload": abort}}
    if legacy:
        expected = {
            "expire-noncurrent-versions": {"abort_incomplete_multipart_upload": abort,
                                          "noncurrent_version_expiration": [{"noncurrent_days": 7}]},
            "remove-expired-delete-markers": {"expiration": [{"expired_object_delete_marker": True}]},
        }

    def configured(value):
        if isinstance(value, list):
            return [configured(item) for item in value]
        if isinstance(value, dict):
            return {key: configured(item) for key, item in value.items()
                    if item is not None and item != [] and not (key == "prefix" and item == "")}
        return value

    try:
        for rule in rules:
            actions = expected.pop(rule["id"])
            if digest_json(configured(rule)) != digest_json({
                    "id": rule["id"], "status": "Enabled", "filter": [{}], **actions}):
                raise ValueError
        if expected:
            raise ValueError
    except (KeyError, TypeError, ValueError):
        raise ValueError("Unexpected backup lifecycle rules or filters.") from None


def verify_backup_lifecycle(plan, prior, planned, by_address, drift, *, initial, refresh_only, transition):
    address = BACKUP_LIFECYCLE
    change = by_address.get(address, {})
    values = planned.get(address, {}).get("values", {})
    previous = prior.get(address, {}).get("values")
    if BACKUP_BUCKET not in managed_addresses(planned):
        raise ValueError("The persistent resource inventory requires the backup bucket.")
    # The standalone resource owns lifecycle configuration. The deprecated
    # inline field is also provider-computed when no inline block is declared.
    # Permit unchanged readback, but require configuration and plan evidence
    # that the bucket itself is not managing or changing the lifecycle.
    configured = [resource for resource in plan.get("configuration", {}).get("root_module", {}).get("resources", [])
                  if resource.get("address") == BACKUP_BUCKET]
    bucket_change = by_address.get(BACKUP_BUCKET, {})
    inline = planned[BACKUP_BUCKET]["values"].get("lifecycle_rule")
    previous_inline = prior.get(BACKUP_BUCKET, {}).get("values", {}).get("lifecycle_rule")
    if (len(configured) != 1 or configured[0].get("mode") != "managed" or
            not isinstance(configured[0].get("expressions"), dict) or
            "lifecycle_rule" in configured[0]["expressions"] or
            any(item["address"] == BACKUP_BUCKET for item in drift)):
        raise ValueError("The backup bucket must have no competing inline lifecycle configuration and be free of drift.")
    if not refresh_only:
        unknown = bucket_change.get("after_unknown", {})
        if (not bucket_change or not isinstance(unknown, dict) or
                (bucket_change.get("before") or {}).get("lifecycle_rule") != previous_inline or
                (bucket_change.get("after") or {}).get("lifecycle_rule") != inline or
                (initial and (previous_inline is not None or inline not in (None, []) or
                              type(unknown.get("lifecycle_rule", False)) is not bool)) or
                (not initial and (inline != previous_inline or has_unknown(unknown.get("lifecycle_rule", False))))):
            raise ValueError("The backup bucket cannot change its inline lifecycle readback.")
    bucket = planned[BACKUP_BUCKET]["values"].get("id")
    versioning = planned.get(BACKUP_VERSIONING, {}).get("values", {})
    configuration = versioning.get("versioning_configuration") or []
    if (len(configuration) != 1 or configuration[0].get("status") != "Enabled" or
            versioning.get("bucket") != bucket or BACKUP_VERSIONING not in managed_addresses(planned)):
        raise ValueError("The backup bucket must retain versioning.")
    if (address not in managed_addresses(planned) or
            any(item["address"] in (address, BACKUP_VERSIONING) for item in drift) or
            any(item["address"] in (address, BACKUP_VERSIONING, BACKUP_POLICY) and
                (item.get("previous_address") or item.get("deposed") or item["mode"] != "managed" or
                 item["change"].get("importing") is not None) for item in plan.get("resource_changes", [])) or
            values.get("bucket") != bucket or
            (not initial and (not bucket or address not in managed_addresses(prior) or
                              prior.get("aws_s3_bucket.backups", {}).get("values", {}).get("id") != bucket))):
        raise ValueError("The protected backup lifecycle must retain its address and bucket without drift.")
    verify_backup_rules(values.get("rule"))
    if refresh_only:
        return
    action = "create" if initial else "update" if transition else "no-op"
    unknown = change.get("after_unknown", {})
    after = change.get("after") or {}
    if (change.get("actions") != [action] or change.get("before") != previous or
            not isinstance(unknown, dict) or has_unknown(unknown.get("rule", False)) or
            after.get("rule") != values["rule"] or after.get("bucket") != bucket or
            (initial and not bucket and unknown.get("bucket") is not True) or
            (not initial and (has_unknown(unknown) or after != values or previous != values and not transition))):
        raise ValueError("The protected backup lifecycle requires a separate exact transition.")


def database_backup_policy(arn, cluster, *, legacy=False):
    actions = ["s3:PutObject", "s3:GetObject", "s3:AbortMultipartUpload"]
    if legacy:
        actions.insert(2, "s3:DeleteObject")
    return {"Version": "2012-10-17", "Statement": [
        {"Effect": "Allow", "Action": "s3:ListBucket", "Resource": arn},
        {"Effect": "Allow", "Action": actions, "Resource": f"{arn}/databases/{cluster}*"},
    ]}


def verify_retention_transition(plan, prior, planned, by_address, flags, before):
    """Offline review only. No operator mode or apply receipt authorizes this change."""
    expected = PERSISTENT_INSTANCES | expected_runtime(plan, fenced=False)
    edits = {BACKUP_LIFECYCLE, BACKUP_POLICY, *DATABASE_POLICIES}
    if (plan.get("complete", True) is not True or plan.get("deferred_changes") or
            flags != before or flags != {"runtime_enabled": True, "runtime_access_fenced": False} or
            plan.get("resource_drift") or any(not unchanged_output(c) for c in plan["output_changes"].values()) or
            managed_addresses(prior) != expected or managed_addresses(planned) != expected or
            {r["address"] for r in plan["resource_changes"] if r["mode"] == "managed"} != expected):
        raise ValueError("Retention transition requires the complete unchanged open runtime without drift.")
    for resource in plan["resource_changes"]:
        address, change = resource["address"], resource["change"]
        if (resource.get("previous_address") or resource.get("deposed") or change.get("importing") is not None or
                has_unknown(change.get("after_unknown", {})) or
                change["actions"] != (["update"] if address in edits else ["no-op"])):
            raise ValueError("Only the four reviewed retention updates are permitted.")
        if address not in expected:
            continue
        old, new = prior[address]["values"], planned[address]["values"]
        field = "rule" if address == BACKUP_LIFECYCLE else "policy"
        if (change["before"] != old or change["after"] != new or
                old != (new | {field: old[field]} if address in edits else new)):
            raise ValueError("Retention transition changed an unrelated field or identity.")

    verify_backup_rules(prior[BACKUP_LIFECYCLE]["values"]["rule"], legacy=True)
    bucket = planned["aws_s3_bucket.backups"]["values"]["id"]
    environment = plan["variables"]["environment"]["value"]
    account = plan["planned_values"]["outputs"]["account_id"]["value"]
    arn = f"arn:aws:s3:::{bucket}"
    if (not re.fullmatch(rf"trove-{environment}-backups-[a-z0-9-]+", bucket) or
            plan["planned_values"]["outputs"]["backup_bucket"]["value"] != bucket):
        raise ValueError("Expected the existing versioned backup bucket.")
    verify_fenced_document(strict_json(prior[BACKUP_POLICY]["values"]["policy"]), "backups", arn,
                           f"arn:aws:iam::{account}:role/trove-{environment}-deployer", fenced=False, legacy=True)
    for address, cluster in DATABASE_POLICIES.items():
        for inventory in (prior, planned):
            values = inventory[address]["values"]
            policy = database_backup_policy(arn, cluster, legacy=inventory is prior)
            if (values["role"] != f"trove-{environment}-{cluster}-backup" or values["name"] != f"{cluster}-backup" or
                    strict_json(values["policy"]) != policy):
                raise ValueError("Unexpected database archive permissions.")


def verify_archive_generation_plan(plan):
    """Infrastructure plans keep the applied archive generation or record a new one.

    The value names archives and data and changes no resource. A bounded plan
    without a generation is refused, so an applied one is never removed.
    """
    requested = plan["variables"].get("archive_generation", {}).get("value")
    planned = plan["planned_values"]["outputs"].get("archive_generation", {}).get("value")
    change = plan["output_changes"].get("archive_generation", {})
    previous = change.get("before")
    archive_generation.validate(requested, plan["variables"]["recovery_policy"]["value"])
    archive_generation.names(previous)
    prior = (plan.get("prior_state") or {}).get("values", {}).get("outputs", {}).get("archive_generation", {}).get("value")
    # The JSON prior state evaluates the outputs with the planned variables, so it may already hold the new value.
    if prior not in (None, previous, requested):
        raise ValueError("The previously applied archive generation is inconsistent.")
    if requested != planned or change.get("after") != requested or change.get("after_unknown", False) is not False:
        raise ValueError("The planned archive generation is missing, unknown or inconsistent.")


def verify_recovery_sources(values):
    """A restored database is created from another archive than the one it writes, and only then has its component."""
    components = strict_json(values["infrastructure_components"])
    for cluster, name in archive_generation.names(values["archive_generation"] or None).items():
        source = values[cluster.replace("-", "_") + "_recovery_source"]
        if (source != "") != (f"../components/{cluster}-recovery" in components):
            raise ValueError("A recovery bootstrap requires its component and source archive.")
        if source and (not values["archive_generation"] or source == name or
                       not re.fullmatch(rf"{cluster}(-{archive_generation.GENERATION_PATTERN})?", source)):
            raise ValueError("A restored database archives under another generation than its source.")


DATABASE_GENERATION = "TROVE_DATABASE_GENERATION"
GENERATION_WORKLOADS = {("Deployment", "trove-server"), ("CronJob", "trove-artifact-cleanup")}
# Empty when the site has none; absent from values applied before the field existed.
OPTIONAL_SITE_VALUES = ("archive_generation", "trove_db_recovery_source", "keycloak_db_recovery_source")


def verify_database_generation(patches, generation):
    """The server and the artifact cleanup check their database's generation exactly when recovery is bounded.

    The patches of the apps Application set the value in the server's
    configuration and read it in both workloads.
    """
    applications = [patch["patch"] for patch in patches if patch["target"] == {"kind": "Application", "name": "apps"}]
    if len(applications) != 1:
        raise ValueError("Expected one apps Application patch.")
    configured, readers = set(), set()
    # The verifier runs without a YAML library; the committed template writes each patch as "- target:" with its kind
    # and name on the next two lines.
    for block in re.split(r"^ *- target:\n", applications[0], flags=re.MULTILINE)[1:]:
        if DATABASE_GENERATION not in block:
            continue
        target = re.match(r" *kind: (\S+)\n *name: (\S+)\n", block)
        if target is None:
            raise ValueError("Unknown target of the database generation.")
        if target.groups() == ("ConfigMap", "trove-server-config"):
            configured |= set(re.findall(rf'^ *{DATABASE_GENERATION}: "(.*)"$', block, re.MULTILINE))
        elif re.search(rf"- name: {DATABASE_GENERATION}\n *valueFrom:\n *configMapKeyRef:\n *name: trove-server-config\n"
                       rf" *key: {DATABASE_GENERATION}$", block, re.MULTILINE):
            readers.add(target.groups())
        else:
            raise ValueError("A workload does not read the configured database generation.")
    if (configured, readers) != (({generation}, GENERATION_WORKLOADS) if generation else (set(), set())):
        raise ValueError("The server and the artifact cleanup must check the database generation exactly when recovery is bounded.")


ROOT_ARCHIVE_COMPUTED_FIELDS = {"metadata.annotations", "metadata.labels", "spec.source.targetRevision",
                                "spec.source.kustomize.commonAnnotations"}
SITE_JSON_FIELDS = {"infrastructure_components", "identity_provider_settings", "identity_claim", "team_invitation_domains",
                    "initial_teams", "apps_components", "inference_provider_settings", "directory_settings"}


SITE_TEMPLATE = "terraform/aws-cluster/site-patches.yaml.tftpl"


def canonical_site_patches(values, recovery_mode, template=None):
    """Render only the committed site template, by default of this checkout, using the existing OpenTofu YAML decoder.

    The console runs in an empty private directory without AWS or OpenTofu
    overrides. Site values travel through stdin and are never written to disk.
    Site values applied before a generation or recovery field existed render
    without it. Other historical or customized roots need reconciliation.
    """
    if type(values) is not dict or values.get("recovery_mode") != recovery_mode:
        raise ValueError("Unknown root recovery site values.")
    if template is None:
        template = (Path(__file__).resolve().parents[1] / SITE_TEMPLATE).read_text()
    values = {name: "" for name in OPTIONAL_SITE_VALUES} | values
    required = set(re.findall(r"\$\{([a-z_]+)\}", template)) | {"recovery_mode"}
    if set(values) != required or any(type(value) is not str or not value.isprintable() and value != "" for value in values.values()):
        raise ValueError("Missing or noncanonical root site values.")
    for name, value in values.items():
        if name in SITE_JSON_FIELDS:
            strict_json(value)
        elif name.endswith("_peers") or name == "default_tags":
            expected_type = list if name.endswith("_peers") else dict
            if type(strict_json(value)) is not expected_type:
                raise ValueError("Invalid root site JSON interpolation.")
        elif name in OPTIONAL_SITE_VALUES and value == "":
            continue
        elif not re.fullmatch(r'[A-Za-z0-9:/.,_-]+', value):
            raise ValueError("Noncanonical root site interpolation.")
    overlay = values["infrastructure_overlay"]
    suffix = "-disposable" if recovery_mode == "disposable" else ""
    if recovery_mode not in ("bounded", "disposable") or overlay not in ("aws" + suffix, "aws-dev" + suffix):
        raise ValueError("Unexpected archive infrastructure overlay.")
    for field, prefix_order in (
        ("infrastructure_components", ("identity-provider", "directory", "staging-certificate", "certificate-publication",
                                       "certificate-issuance", "consumers-closed", "consumers-internal",
                                       "trove-db-recovery", "keycloak-db-recovery")),
        ("apps_components", ("inference-provider", "staging-certificate", "consumers-internal")),
    ):
        components = strict_json(values[field])
        allowed = [f"../components/{name}" for name in prefix_order]
        if type(components) is not list or components != [name for name in allowed if name in components]:
            raise ValueError("Unknown or ambiguous root overlay components.")
    verify_recovery_sources(values)
    if values["apps_overlay"] not in (overlay.removesuffix("-disposable"), "closed"):
        raise ValueError("Unexpected root application overlay.")
    encoded = base64.b64encode(json.dumps(values).encode()).decode("ascii")
    environment = {key: value for key, value in os.environ.items() if not key.startswith(("AWS_", "TF_", "TOFU_"))}
    environment.update(TF_CLI_CONFIG_FILE=os.devnull, TF_IN_AUTOMATION="1", TF_INPUT="0", CHECKPOINT_DISABLE="1")
    with tempfile.TemporaryDirectory(prefix="trove-site-render-") as directory:
        (Path(directory) / "site.tftpl").write_text(template)
        expression = f'jsonencode(yamldecode(templatefile("site.tftpl", jsondecode(base64decode("{encoded}")))))\n'
        try:
            result = subprocess.run(["tofu", "console", "-no-color"], cwd=directory, env=environment,
                                    input=expression, text=True, capture_output=True, check=True, timeout=120)
            patches = strict_json(strict_json(result.stdout))
        except (OSError, subprocess.SubprocessError, ValueError, TypeError) as error:
            # The console echoes no input on failure; its message names the template line.
            detail = (getattr(error, "stderr", None) or "").strip() or type(error).__name__
            raise ValueError(f"Could not render canonical root archive patches offline: {detail}") from None
    if type(patches) is not list or not patches:
        raise ValueError("Missing canonical root site patches.")
    return patches


def _populated(value):
    """Whether a provider value has any leaf. The provider returns an absent object with every member null."""
    if type(value) in (dict, list):
        return any(_populated(item) for item in (value.values() if type(value) is dict else value))
    return value is not None


def _root_fields(value, allowed):
    # Kubernetes provider objects may include absent optional fields as null
    # or empty collections. No additional populated source selectors are allowed.
    if type(value) is not dict or any(key not in allowed and _populated(item) for key, item in value.items()):
        raise ValueError("Unknown or noncanonical root archive configuration.")
    return {key: item for key, item in value.items() if key in allowed}


def _verify_root_document(document, expected, *, revision_unknown=False):
    if (type(document) is not dict or document.get("apiVersion") != "argoproj.io/v1alpha1" or
            document.get("kind") != "Application" or type(document.get("metadata")) is not dict or
            document["metadata"].get("name") != "root-aws" or document["metadata"].get("namespace") != "argocd"):
        raise ValueError("Missing or malformed root Application archive binding.")
    spec = document.get("spec")
    if type(spec) is not dict or spec.get("sources") not in (None, []) or spec.get("project") != "trove":
        raise ValueError("Unknown or ambiguous root source.")
    destination = _root_fields(spec.get("destination"), {"server", "namespace"})
    if destination != {"server": "https://kubernetes.default.svc", "namespace": "argocd"}:
        raise ValueError("Unexpected root archive destination.")
    source = _root_fields(spec.get("source"), {"repoURL", "path", "targetRevision", "kustomize"})
    revision = source.get("targetRevision")
    if (source.get("repoURL") != "https://github.com/SchmiedmayerLab/Trove.git" or
            source.get("path") != "TroveInfrastructure/argocd-apps/aws" or
            not (type(revision) is str and re.fullmatch(r"[0-9a-f]{40}", revision) or revision_unknown and revision is None)):
        raise ValueError("Unexpected root archive source.")
    kustomize = _root_fields(source.get("kustomize"), {"patches", "commonAnnotations", "forceCommonAnnotations"})
    patches = kustomize.get("patches")
    if kustomize.get("forceCommonAnnotations") is not True or type(patches) is not list:
        raise ValueError("Missing known root archive patches.")
    normalized = []
    for entry in patches:
        patch = _root_fields(entry, {"patch", "target"})
        patch["target"] = _root_fields(patch.get("target"), {"kind", "name"})
        normalized.append(patch)
    if normalized != expected:
        raise ValueError("Root archive patches differ from the canonical applied archive generation.")


def _root_archive_unknown(mask):
    if mask is True or type(mask) is not dict:
        return has_unknown(mask)
    metadata = mask.get("metadata", {})
    if (has_unknown(mask.get("apiVersion", False)) or has_unknown(mask.get("kind", False)) or
            (has_unknown(metadata) if type(metadata) is not dict else
             has_unknown(metadata.get("name", False)) or has_unknown(metadata.get("namespace", False)))):
        return True
    spec = mask.get("spec", {})
    if spec is True or type(spec) is not dict:
        return has_unknown(spec)
    if any(has_unknown(spec.get(key, False)) for key in ("sources", "project", "destination")):
        return True
    source = spec.get("source", {})
    if source is True or type(source) is not dict:
        return has_unknown(source)
    kustomize = source.get("kustomize", {})
    return (any(has_unknown(value) for key, value in source.items() if key not in ("targetRevision", "kustomize")) or
            (has_unknown(kustomize) if type(kustomize) is not dict else
             any(has_unknown(value) for key, value in kustomize.items() if key != "commonAnnotations")))


def _verify_root_archive(values, expected, *, observed=None, mask=None, creating=False):
    """`observed` are the patches of the live root, when an interrupted apply has changed it but not the state."""
    live = observed or expected
    if type(values) is not dict or type(values.get("computed_fields")) is not list or (
            len(values["computed_fields"]) != len(ROOT_ARCHIVE_COMPUTED_FIELDS) or
            set(values["computed_fields"]) != ROOT_ARCHIVE_COMPUTED_FIELDS):
        raise ValueError("Unknown root archive provider fields.")
    mask = {} if mask is None else mask
    if type(mask) is not dict or has_unknown(mask.get("manifest", False)) or has_unknown(mask.get("computed_fields", False)):
        raise ValueError("Unknown configured root archive patches.")
    _verify_root_document(values.get("manifest"), expected)
    observed = values.get("object")
    object_mask = mask.get("object", {})
    if creating and object_mask is True and observed in (None, {}):
        # There is no existing API object on initial creation. The known
        # manifest controls patches, and they are not provider-computed fields.
        return
    if _root_archive_unknown(object_mask):
        raise ValueError("Unknown effective provider root archive patches.")
    spec_mask = object_mask.get("spec", {}) if type(object_mask) is dict else {}
    source_mask = spec_mask.get("source", {}) if type(spec_mask) is dict else {}
    _verify_root_document(observed, live, revision_unknown=type(source_mask) is dict and source_mask.get("targetRevision") is True)


def applied_site_patches(values, recovery_mode, root):
    """The patches of the prior root, from the template of this checkout or of the commit that the root runs.

    A new commit can change the template and its site values. The running commit rendered the root before that change.
    The caller compares the result with the root, so patches from any other source stay refused.
    """
    def rendered(template=None):
        try:
            patches = canonical_site_patches(values, recovery_mode, template)
            _verify_root_document(root.get("manifest"), patches)
            return patches
        except ValueError:
            return None

    current = rendered()
    if current is None and (template := _running_site_template(root)) is not None:
        current = rendered(template)
    return canonical_site_patches(values, recovery_mode) if current is None else current


def _running_site_template(root):
    """The committed template of the revision that the live root runs, or None when this checkout does not have it."""
    try:
        revision = root["object"]["spec"]["source"]["targetRevision"]
    except (LookupError, TypeError):
        return None
    if type(revision) is not str or not re.fullmatch(r"[0-9a-f]{40}", revision):
        return None
    result = subprocess.run(["git", "show", f"{revision}:./{SITE_TEMPLATE}"], cwd=Path(__file__).resolve().parents[1],
                            text=True, capture_output=True, timeout=120)
    return result.stdout if result.returncode == 0 else None


def _verify_root_archive_revisions(before, after):
    # The base overlay also contributes the archive configuration. Normal
    # cluster plans preserve both the configured and deployment-owned revision.
    def revision(values, field):
        return values[field]["spec"]["source"].get("targetRevision")

    if (revision(before, "manifest") != revision(after, "manifest") or
            revision(after, "object") not in (None, revision(before, "object"))):
        raise ValueError("Normal cluster plan changes the root archive source revision.")


def root_sync_off(root):
    """The live root does not sync by itself, so a change of its patches reaches no workload yet."""
    policy = root["object"]["spec"].get("syncPolicy")
    if type(policy) is not dict or "automated" not in policy:
        return False
    # The provider returns a removed policy as an object whose members are all null. An empty object turns sync on.
    automated = policy["automated"]
    return automated is None or type(automated) is dict and (
        automated.get("enabled") is False or bool(automated) and not _populated(automated))


def verify_public_access(snapshots, environment, authorized, closing=False, rendered=None):
    """Consumers become public only through the setup tool, which compares the live databases with the reviewed record.

    They stop only when the operator asks for it, so that an incomplete variable file takes no site offline.
    """
    after, before = ((snapshot.get("terraform_data.site_values", {}).get("values") or {}).get("input") for snapshot in snapshots)
    if after is None:
        return
    before = rendered or before or {}
    # Site values without a recovery source create empty databases.
    if "kubernetes_manifest.root" not in snapshots[1] and bool(after.get("trove_db_recovery_source")) != bool(
            after.get("keycloak_db_recovery_source")):
        raise ValueError("A rebuilt runtime restores both databases or neither.")
    if (after["public_access"] == "true" and before.get("public_access") != "true" and
            environment != "tlsrehearsal" and not authorized):
        raise ValueError("Only the cluster stage of setup_aws_environment.py opens public access, with its activation evidence.")
    if not closing and (before.get("public_access") == "true" and after["public_access"] != "true" or
                        before.get("apps_overlay") not in (None, "closed") and after["apps_overlay"] == "closed"):
        raise ValueError("This plan stops the consumers of a running site. Set public_access and certificate_serving_ready "
                         "to true in the variable file, or pass --close-public-access to close the site.")


def rendered_site_values(snapshots, outputs, earlier):
    """The site values that the prior root shows: the applied ones, or earlier ones after an interrupted apply.

    OpenTofu records new site values before it changes the root. When an apply ends between the two, the next plan leaves the
    values as they are and only updates the root. In that plan the root may still be exactly what values rendered that
    setup_aws_environment.py kept before the apply. They then count as the applied ones in every comparison.

    An OpenTofu process that was killed after the API had accepted the new root leaves the earlier `manifest` in the state,
    while the refreshed `object` shows the planned values. The state can then also hold the earlier site values. Without
    recorded values that match the root the result is None, and the root must show the applied ones.
    """
    planned, prior = ((snapshot.get("terraform_data.site_values", {}).get("values") or {}).get("input") for snapshot in snapshots)
    root = snapshots[1].get("kubernetes_manifest.root")
    if root is not None and prior is not None and planned == prior:
        mode = outputs.get("recovery_policy", {}).get("mode", "bounded")
        applied = canonical_site_patches(planned, mode)
        for values in (prior, *reversed(earlier)):
            try:
                patches = canonical_site_patches(values, mode)
                _verify_root_archive(root["values"], patches, observed=applied if _root_shows(root["values"], applied) else patches)
            except (LookupError, TypeError, ValueError):
                continue
            return values
    return prior if prior in earlier else None


def _root_shows(values, patches):
    """The live root, as the provider read it, has exactly these patches."""
    try:
        _verify_root_document(values.get("object"), patches)
    except (LookupError, TypeError, ValueError):
        return False
    return True


def verify_cluster_archive_generation(plan, snapshots, outputs, rendered=None):
    """`rendered` are the site values that the prior root shows, when they are not the applied ones."""
    requested = plan["variables"].get("archive_generation", {}).get("value")
    archive_generation.require_applied(requested, outputs)
    planned, prior = snapshots
    site_address = "terraform_data.site_values"
    root_address = "kubernetes_manifest.root"
    prior_site = prior.get(site_address, {}).get("values")
    planned_site = planned.get(site_address, {}).get("values")
    if "archive_generation" in plan["variables"] or requested is not None or root_address in prior or root_address in planned:
        archive_generation.require_existing_root(prior_site)
        if planned_site is not None and archive_generation.site_generation(planned_site.get("input")) != requested:
            raise ValueError("Planned site archive generation differs from the applied binding.")
    if root_address not in prior and root_address not in planned:
        if any(item["address"] == root_address for section in ("resource_changes", "resource_drift")
               for item in plan.get(section, [])):
            raise ValueError("Root archive changes lack known root snapshots.")
        return
    if root_address not in planned or planned_site is None or (root_address in prior and prior_site is None):
        raise ValueError("The root plan has no known archive generation site values.")
    if "archive_generation" in plan["variables"] and "archive_generation" not in planned_site["input"]:
        raise ValueError("Missing planned site archive generation marker.")
    if prior_site is not None and prior_site.get("input") != prior_site.get("output"):
        raise ValueError("Previously applied root site values are inconsistent.")
    if planned_site.get("output") is not None and planned_site["output"] != planned_site["input"]:
        raise ValueError("Planned root site values are inconsistent.")
    recovery_mode = outputs.get("recovery_policy", {}).get("mode", "bounded")
    recorded, rendered = rendered is not None, rendered or (prior_site or {}).get("input")
    before_patches = applied_site_patches(rendered, recovery_mode, prior[root_address]["values"]) if root_address in prior else None
    after_patches = canonical_site_patches(planned_site["input"], recovery_mode)
    # Only the root of a recorded rendering can already show the planned one. See rendered_site_values.
    patched = (recorded and before_patches is not None and before_patches != after_patches and
               _root_shows(prior[root_address]["values"], after_patches))
    live_patches = after_patches if patched else before_patches
    verify_database_generation(after_patches, requested)
    changes = {item["address"]: item["change"] for item in plan.get("resource_changes", [])}
    drift = {item["address"]: item["change"] for item in plan.get("resource_drift", [])}
    site_change = changes.get(site_address)
    if site_change:
        site_mask = site_change.get("after_unknown", {})
        site_after, site_before = site_change.get("after"), site_change.get("before")
        if (type(site_mask) is not dict or has_unknown(site_mask.get("input", False)) or type(site_after) is not dict or
                site_after.get("input") != planned_site["input"] or
                prior_site is not None and (type(site_before) is not dict or site_before.get("input") != prior_site["input"])):
            raise ValueError("Unknown or inconsistent planned archive site values.")
    if site_address in drift and drift[site_address].get("before") != drift[site_address].get("after"):
        raise ValueError("Applied archive site values drifted.")
    change = changes.get(root_address)
    creating = before_patches is None
    if creating and (change is None or change.get("actions") != ["create"] or change.get("before") is not None):
        raise ValueError("Initial root archive binding lacks a known creation plan.")
    if not creating and (change is None and before_patches != after_patches or
                         change is not None and change.get("actions") not in (["update"], ["no-op"])):
        raise ValueError("Existing root archive binding lacks a known update plan.")
    if before_patches is not None:
        _verify_root_archive(prior[root_address]["values"], before_patches, observed=live_patches)
    mask = change.get("after_unknown", {}) if change else {}
    if type(mask) is not dict:
        raise ValueError("Unknown planned root archive state.")
    _verify_root_archive(planned[root_address]["values"], after_patches, mask=mask, creating=creating)
    if not creating:
        _verify_root_archive_revisions(prior[root_address]["values"], planned[root_address]["values"])
    if change is not None:
        if before_patches is not None:
            _verify_root_archive(change.get("before"), before_patches, observed=live_patches)
        _verify_root_archive(change.get("after"), after_patches, mask=mask, creating=creating)
        if not creating:
            _verify_root_archive_revisions(prior[root_address]["values"], change["before"])
            _verify_root_archive_revisions(prior[root_address]["values"], change["after"])
    if root_address in drift:
        if before_patches is None:
            raise ValueError("Unexpected existing root archive drift.")
        _verify_root_archive(drift[root_address].get("before"), before_patches)
        _verify_root_archive(drift[root_address].get("after"), before_patches, observed=live_patches)
    # The server stops serving at once when its configured generation differs from the one its database holds.
    if (not creating and not patched and archive_generation.site_generation(rendered) != requested and
            not root_sync_off(prior[root_address]["values"])):
        raise ValueError("The archive generation of a running environment changes only while automated sync of the root "
                         "is off. Run the reset or close first.")


def verify_runtime_plan(plan, *, setup=False, policy_change=False, desired_policy=None, retention_transition=False, operator=False):
    if plan.get("errored") is not False:
        raise ValueError("The AWS infrastructure plan is errored or incomplete.")
    verify_archive_generation_plan(plan)
    outputs = plan["planned_values"]["outputs"]
    changes = plan["output_changes"]
    flags = {}
    before = {}
    for name in ("runtime_enabled", "runtime_access_fenced"):
        value = outputs[name]["value"]
        if (type(value) is not bool or changes[name].get("after_unknown") is not False or
                changes[name]["after"] is not value or runtime_flag(plan, name) is not value):
            raise ValueError(f"The planned {name} value is missing, unknown or inconsistent.")
        flags[name] = value
        # OpenTofu's prior_state contains refreshed outputs. output_changes.before
        # records the actual applied output, including for refresh-only plans.
        previous = changes[name].get("before")
        if previous is not None and type(previous) is not bool:
            raise ValueError(f"The previously applied {name} value is invalid.")
        before[name] = previous

    planned = planned_resources(plan)
    prior = root_resources((plan.get("prior_state") or {}).get("values", {}))
    resource_changes = plan.get("resource_changes", [])
    by_address = {resource["address"]: resource["change"] for resource in resource_changes}
    drift = [resource for resource in plan.get("resource_drift", []) if not bucket_readback(resource)]
    if any(resource["address"].startswith("module.") for resource in resource_changes + drift):
        raise ValueError("The AWS runtime plan contains unexpected nested resource changes.")
    certificate_enabled = certificate_persistence_enabled(plan)
    if not certificate_enabled and CERTIFICATE_RUNTIME & (set(prior) | set(planned) | set(by_address) |
                                                           {resource["address"] for resource in drift}):
        raise ValueError("Certificate publisher resources must be absent when persistent certificate setup is disabled.")
    if certificate_enabled and flags["runtime_enabled"] and not CERTIFICATE_RUNTIME <= managed_addresses(planned):
        raise ValueError("The enabled runtime requires the complete expected runtime certificate publisher inventory.")
    if certificate_enabled:
        verify_certificate_publisher_plan(plan, planned, prior, by_address, enabled=flags["runtime_enabled"])
    refresh_only = refreshes_only(plan)
    # Ordinary setup has no authority to configure lifecycle or replication for
    # any bucket except the already reviewed backup lifecycle resource.
    for address in set(planned) | set(prior) | set(by_address) | {resource["address"] for resource in drift}:
        if (address.startswith(("aws_s3_bucket_lifecycle_configuration.", "aws_s3_bucket_replication_configuration.")) and
                address != "aws_s3_bucket_lifecycle_configuration.backups"):
            raise ValueError("Only the backup bucket may have a lifecycle configuration, and no bucket may have replication.")
    if len(by_address) != len(resource_changes):
        raise ValueError("The AWS plan has ambiguous resource changes.")
    if any(value is None for value in before.values()):
        # Refreshed prior_state data reads alone are normal on a first plan.
        # Existing managed resources, drift or applied outputs require a separate
        # validated legacy migration before entering the lifecycle.
        if (any(value is not None for value in before.values()) or managed_addresses(prior) or
                any(resource.get("mode") == "managed" for resource in drift) or
                any(change.get("before") is not None for change in changes.values()) or
                any(resource["mode"] == "managed" and (resource["change"].get("before") is not None or
                    resource["change"].get("actions") != ["create"]) for resource in resource_changes)):
            raise ValueError("Missing previously applied runtime lifecycle flags require separate legacy reconciliation.")
    if refresh_only and before != flags:
        raise ValueError("A refresh-only plan cannot change the applied runtime lifecycle flags.")
    if refresh_only:
        verify_retained_inventory(prior, planned, by_address, drift, refresh_only=True)
    verify_recovery_policy(plan, before, flags, refresh_only=refresh_only, policy_change=policy_change,
                           desired_policy=desired_policy, prior=prior)
    verify_backup_lifecycle(plan, prior, planned, by_address, drift, initial=before["runtime_enabled"] is None,
                            refresh_only=refresh_only, transition=retention_transition)
    verify_persistent_values(planned)
    if retention_transition:
        if setup or policy_change or refresh_only:
            raise ValueError("Retention transition requires a separate plan.")
        verify_retention_transition(plan, prior, planned, by_address, flags, before)
    if setup or policy_change:
        if not flags["runtime_enabled"] or flags["runtime_access_fenced"] or before["runtime_access_fenced"] is True:
            raise ValueError("Normal setup requires an enabled runtime with its access fence already open, or initial provisioning.")
    for resource in resource_changes:
        if resource["mode"] == "managed" and any(action in ("delete", "forget") for action in resource["change"]["actions"]):
            if resource["address"] not in RUNTIME_INSTANCES:
                raise ValueError(f"The plan deletes or replaces a protected or unknown resource: {resource['address']}.")
    known = PERSISTENT_INSTANCES | RUNTIME_INSTANCES
    if (not managed_addresses(prior) | managed_addresses(planned) <= known or
            any(resource.get("mode") == "managed" and resource["address"] not in known for resource in resource_changes + drift)):
        raise ValueError("The plan contains a managed resource outside the persistent and runtime resource inventory.")

    initial_fence = (before == {"runtime_enabled": True, "runtime_access_fenced": False} and
                     flags == {"runtime_enabled": True, "runtime_access_fenced": True})
    if initial_fence:
        verify_initial_fence(plan, prior, planned, resource_changes, by_address, drift)
        return

    if (not flags["runtime_enabled"] or before["runtime_enabled"] is False) and (
            not flags["runtime_access_fenced"] or before["runtime_access_fenced"] is not True or before["runtime_enabled"] is None):
        raise ValueError("Runtime removal and fenced restoration require the previously applied runtime access fence.")
    removal = (before["runtime_access_fenced"] is True and flags == {"runtime_enabled": False, "runtime_access_fenced": True})
    if not removal:
        for resource in resource_changes:
            if resource["mode"] == "managed" and any(action in ("delete", "forget") for action in resource["change"]["actions"]):
                raise ValueError("Runtime deletion or replacement requires the verified runtime-removal plan.")
            if resource["mode"] == "managed" and (resource["change"]["actions"] not in (["no-op"], ["create"], ["update"]) or
                                                  resource.get("previous_address") or resource["change"].get("importing") is not None):
                raise ValueError(f"The plan may only create or update resources, not move or adopt them: {resource['address']}.")
        repair = (before == flags == {"runtime_enabled": True, "runtime_access_fenced": False} and
                  not (setup or policy_change or retention_transition or refresh_only))
        for resource in drift:
            if (resource.get("mode") == "managed" and
                    any(action in ("delete", "forget") for action in resource.get("change", {}).get("actions", [])) and
                    not (repair and restores_spend_limit_removal(resource, prior, by_address))):
                raise ValueError("A missing managed resource requires separate reconciliation before changing the runtime.")

    if before["runtime_access_fenced"] is True and flags["runtime_enabled"] and not flags["runtime_access_fenced"]:
        if before["runtime_enabled"] is not True:
            raise ValueError("Reopening requires a previously applied runtime access fence and an already enabled runtime.")
        verify_retained_inventory(prior, planned, by_address, drift, refresh_only=False, changing_fence=True)
        expected = expected_runtime(plan, fenced=True) | PERSISTENT_INSTANCES
        if managed_addresses(prior) != expected or managed_addresses(planned) != expected | FENCED_ACCESS:
            raise ValueError("Reopening requires the complete fenced runtime and may only add its access resources.")
        if any(resource["mode"] == "managed" for resource in drift):
            raise ValueError("Reopening requires the complete managed inventory to be free of drift.")
        for resource in resource_changes:
            if resource["mode"] != "managed":
                continue
            address = resource["address"]
            change = resource["change"]
            if resource.get("previous_address") or change.get("importing"):
                raise ValueError("Reopening may not move or adopt managed resources.")
            if address in FENCED_ACCESS:
                if change["actions"] != ["create"] or change.get("before") is not None:
                    raise ValueError("Reopening may only recreate the DNS record and deployment access entry.")
            elif address not in BUCKET_POLICIES:
                if (address not in expected or change["actions"] != ["no-op"] or
                        change.get("before") != change.get("after") or prior[address]["values"] != planned[address]["values"]):
                    raise ValueError("Reopening may only change the intended access and bucket policies.")
        changed_managed = {resource["address"] for resource in resource_changes if resource["mode"] == "managed"}
        if changed_managed != expected | FENCED_ACCESS:
            raise ValueError("Reopening requires a change entry for the complete inventory and both intended access resources.")
        verify_reopened_access(plan, prior, planned)
        verify_bucket_fences(plan, planned, by_address, readback=False, transition_prior=prior, opening=True)
        # The operator adds reopening_evidence, which a plan alone does not contain.
        if not operator:
            raise ValueError("Reopening requires the saved-plan operator, which checks the live archives and the cluster state.")
        return

    if flags["runtime_access_fenced"] and before["runtime_access_fenced"] is not True:
        raise ValueError("Initial fencing requires an existing enabled, open runtime.")
    if not flags["runtime_enabled"] or before["runtime_enabled"] is False or (before["runtime_access_fenced"] is True and flags["runtime_access_fenced"]):
        if not flags["runtime_access_fenced"] or before["runtime_access_fenced"] is not True or before["runtime_enabled"] is None:
            raise ValueError("Runtime removal and fenced restoration require the previously applied runtime access fence.")
        verify_retained_inventory(prior, planned, by_address, drift, refresh_only=refresh_only)
        for resource in resource_changes:
            if resource["mode"] != "managed":
                continue
            if resource.get("previous_address") or resource["change"].get("importing"):
                raise ValueError("The fenced plan may not move or adopt managed resources.")
        if (FENCED_ACCESS & (set(prior) | set(planned) | set(by_address)) or
                any(resource["address"] in FENCED_ACCESS for resource in drift)):
            raise ValueError("Public DNS and automated deployment access must already be absent while the runtime is fenced.")
        verify_bucket_fences(plan, planned, by_address, readback=not flags["runtime_enabled"])
        if flags["runtime_enabled"]:
            if managed_addresses(planned) != PERSISTENT_INSTANCES | expected_runtime(plan, fenced=True):
                raise ValueError("Fenced restoration requires the complete expected runtime inventory.")
            if not refresh_only and {resource["address"] for resource in resource_changes if resource["mode"] == "managed"} != managed_addresses(planned):
                raise ValueError("Fenced restoration requires change entries for the complete expected runtime inventory.")
            if any(resource["mode"] == "managed" and resource["address"] not in PERSISTENT_INSTANCES and
                   resource["change"]["actions"] not in (["no-op"], ["create"], ["update"]) for resource in resource_changes):
                raise ValueError("Fenced restoration may only recreate or update the replaceable runtime.")
            return
        if managed_addresses(planned) != PERSISTENT_INSTANCES:
            raise ValueError("Runtime removal must retain exactly the existing persistent resource inventory.")
        # Applies again to what a removal that stopped has left. Its outputs already describe the disabled runtime.
        deleted = set()
        for resource in resource_changes:
            if resource["mode"] == "managed" and resource["address"] not in PERSISTENT_INSTANCES:
                if resource["address"] not in RUNTIME_INSTANCES or resource["change"]["actions"] != ["delete"]:
                    raise ValueError("Runtime removal may only delete known replaceable runtime instances.")
                deleted.add(resource["address"])
        if deleted != managed_addresses(prior) - PERSISTENT_INSTANCES:
            raise ValueError("Runtime removal must account for every existing replaceable runtime instance.")
        checks = [check for check in plan.get("checks", []) if check["address"]["to_display"] == "output.runtime_enabled"]
        if (len(checks) != 1 or checks[0]["status"] != "pass" or not checks[0].get("instances") or
                any(instance["status"] != "pass" for instance in checks[0]["instances"])):
            raise ValueError("The runtime-off fence precondition must have passed during planning.")
    elif before["runtime_enabled"] is not None:
        verify_bucket_fences(plan, planned, by_address, readback=False, opening=True)
        # A retention transition compares the complete inventory itself.
        if not retention_transition:
            verify_persistent_protection(prior, planned, by_address, drift, refresh_only=refresh_only)


# The bucket resource reads these settings back, and other resources manage and check them. The state keeps the
# earlier readback after such a resource changed, so the next plan reports it as drift of the bucket.
BUCKET_READBACK = {
    "aws_s3_bucket.artifacts": {"policy", "server_side_encryption_configuration"},
    BACKUP_BUCKET: {"policy", "server_side_encryption_configuration", "lifecycle_rule", "versioning"},
}
PUBLIC_ACCESS_FLAGS = {"block_public_acls", "block_public_policy", "ignore_public_acls", "restrict_public_buckets"}


def bucket_readback(resource):
    fields = BUCKET_READBACK.get(resource["address"])
    change = resource.get("change", {})
    before, after = change.get("before"), change.get("after")
    return (fields is not None and change.get("actions") == ["update"] and isinstance(before, dict) and isinstance(after, dict) and
            all(before.get(name) == after.get(name) for name in (set(before) | set(after)) - fields))


def verify_persistent_values(planned):
    """Every plan ends with the expected bucket protection, whatever was applied or changed before."""
    for name in PERSISTENT_BUCKETS:
        if f"aws_s3_bucket.{name}" not in planned:
            raise ValueError(f"The persistent resource inventory requires the {name} bucket.")
        bucket = planned[f"aws_s3_bucket.{name}"]["values"].get("id")
        block = planned.get(f"aws_s3_bucket_public_access_block.{name}", {}).get("values", {})
        encryption = planned.get(f"aws_s3_bucket_server_side_encryption_configuration.{name}", {}).get("values", {})
        if block.get("bucket") != bucket or any(block.get(flag) is not True for flag in PUBLIC_ACCESS_FLAGS):
            raise ValueError(f"The {name} bucket must block all public access.")
        rules = encryption.get("rule")
        defaults = rules[0].get("apply_server_side_encryption_by_default") if isinstance(rules, list) and len(rules) == 1 else None
        if (encryption.get("bucket") != bucket or not isinstance(defaults, list) or len(defaults) != 1 or
                defaults[0].get("sse_algorithm") != "AES256" or defaults[0].get("kms_master_key_id")):
            raise ValueError(f"The {name} bucket must keep the expected default encryption.")


def verify_persistent_protection(prior, planned, by_address, drift, *, refresh_only):
    """Limit what an ordinary plan changes on persistent resources.

    Public access blocks, encryption and bucket policies may be updated, because
    verify_persistent_values and verify_bucket_fences accept only the expected
    values as the result. An update therefore repairs drift or applies a policy
    that this file already expects.
    """
    for address in sorted(PERSISTENT_INSTANCES):
        kind = address.split(".")[0]
        old = prior.get(address, {}).get("values")
        new = planned.get(address, {}).get("values")
        change = by_address.get(address, {})
        if kind == "aws_secretsmanager_secret" and old is None and change.get("actions") == ["create"]:
            continue
        editable = {
            "aws_s3_bucket": {"tags", "tags_all"},
            "aws_secretsmanager_secret": {"tags", "tags_all", "recovery_window_in_days"},
            "aws_s3_bucket_policy": {"policy"},
            "aws_s3_bucket_public_access_block": PUBLIC_ACCESS_FLAGS,
            "aws_s3_bucket_server_side_encryption_configuration": {"rule"},
        }.get(kind, set())
        snapshots = [(old, new)] + [(item.get("change", {}).get("before"), item.get("change", {}).get("after"))
                                    for item in drift if item["address"] == address]
        unknown = change.get("after_unknown", {})
        if (not refresh_only and (change.get("before") != old or change.get("after") != new or
                                  change.get("actions") != ["no-op"] and (change.get("actions") != ["update"] or not editable) or
                                  change.get("actions") == ["no-op"] and old != new) or
                type(unknown) is not dict or
                any(has_unknown(value) for name, value in unknown.items() if name not in editable - PUBLIC_ACCESS_FLAGS) or
                any(not first or not second or
                    {name: value for name, value in first.items() if name not in editable} !=
                    {name: value for name, value in second.items() if name not in editable} for first, second in snapshots)):
            raise ValueError(f"Ordinary plans cannot change the protection of {address}.")


def file_digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def configuration_digest(directory):
    files = {path for pattern in ("*.tf", "*.tf.json", "*.tofu", "*.tofu.json", "*.tftpl")
             for path in directory.glob(pattern)} | {directory / ".terraform.lock.hcl"}
    files |= {directory / "../../tools" / name for name in ("verify_aws_runtime_plan.py", "certificate_publisher_identity.py", "archive_generation.py")}
    if directory.name == "aws":
        files |= {directory / "../../tools" / name for name in ("deploy_function.py", "set_aws_revision.py")}
    else:
        modules = directory.parent / "modules"
        files |= {path for pattern in ("*.tf", "*.tf.json", "*.tofu", "*.tofu.json", "*.tftpl")
                  for path in modules.rglob(pattern)}
        files |= {directory / "../.." / name for name in (
            "tools/setup.py", "argocd-apps/aws/project.yaml", "argocd-apps/aws/root-app.yaml",
            "bootstrap/helm-values/base.yaml", "bootstrap/helm-values/aws.yaml",
        )}
    return hashlib.sha256(json.dumps([(os.path.relpath(path, directory), file_digest(path))
                                     for path in sorted(files)]).encode()).hexdigest()


def private_file(path):
    metadata = path.lstat()
    if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != os.getuid() or metadata.st_mode & 0o077:
        raise ValueError("The AWS plan and receipt must be private, regular files owned by the operator.")
    return metadata


def recorded_site_values(path):
    """The site values before the last applies, which setup_aws_environment.py keeps in the operator directory."""
    if path is None:
        return []
    private_file(path)
    values = strict_json(path.read_text())
    if type(values) is not list or any(type(item) is not dict for item in values):
        raise ValueError("The recorded site values are malformed.")
    return values


def validate_planning_arguments(arguments, directory, plan_file, *, mode="runtime"):
    if not arguments or arguments[0] != "plan":
        raise ValueError("A receipt requires a full OpenTofu planning invocation.")
    outputs = []
    targets = []
    refresh_only = False
    destroy = False
    iterator = iter(arguments[1:])
    for argument in iterator:
        option = argument.removeprefix("-") if argument.startswith("--") else argument
        name, _, value = option.partition("=")
        if name in ("-target-file", "-exclude", "-exclude-file") or (name == "-refresh" and value not in ("", "true")):
            raise ValueError("Receipt creation requires a full refreshed plan.")
        if name == "-target":
            targets.append(value)
        if name == "-destroy":
            if mode != "cluster-teardown" or value not in ("", "true"):
                raise ValueError("Destruction requires a separately reviewed cluster-teardown plan.")
            destroy = True
        if name == "-out":
            outputs.append(value if "=" in option else next(iterator, ""))
        if name == "-refresh-only":
            refresh_only = value != "false"
    if targets and (mode != "cluster" or refresh_only or targets not in (
            ["helm_release.argocd"], ["helm_release.argocd", "terraform_data.initial_revision"])):
        raise ValueError("Only the Argo CD bootstrap targets may use a partial cluster plan.")
    if (mode == "cluster-teardown") != destroy or destroy and refresh_only:
        raise ValueError("Cluster teardown requires a saved full destroy plan.")
    if len(outputs) != 1 or not outputs[0] or (directory / outputs[0]).resolve() != plan_file:
        raise ValueError("Receipt creation requires exactly one matching saved-plan output path.")
    return refresh_only, targets


def digest_json(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def explicit_variable_files(arguments, directory):
    files = []
    iterator = iter(arguments[1:])
    for argument in iterator:
        option = argument.removeprefix("-") if argument.startswith("--") else argument
        name, separator, value = option.partition("=")
        if name in ("-var", "-var-file", "-out"):
            value = value if separator else next(iterator, "")
            if not value:
                raise ValueError("A planning argument is missing its value.")
            if name == "-var-file":
                files.append(str(directory / value))
    return files


def variable_inputs(directory, explicit):
    implicit = set(directory.glob("*.auto.tfvars")) | set(directory.glob("*.auto.tfvars.json"))
    implicit |= {path for name in ("terraform.tfvars", "terraform.tfvars.json")
                 if (path := directory / name).exists() or path.is_symlink()}

    def binding(path):
        resolved = path.resolve(strict=True)
        if not resolved.is_file():
            raise ValueError("AWS variable inputs must be regular files.")
        return {"path": str(path), "resolved": str(resolved), "sha256": file_digest(resolved)}

    return {"implicit": [binding(path) for path in sorted(implicit)],
            "explicit": [binding(Path(path)) for path in explicit],
            "environment_sha256": digest_json({name: value for name, value in os.environ.items() if name.startswith("TF_VAR_")})}


def archive_binding(plan, directory):
    """The local archive that the apply uploads. A refresh-only apply uploads none, and its state names the deployed one."""
    if refreshes_only(plan) or not runtime_flag(plan, "runtime_enabled"):
        return None
    planned = planned_resources(plan)
    address = "aws_lambda_function.deploy"
    values = planned[address]["values"]
    filename = values.get("filename")
    source_hash = values.get("source_code_hash")
    if not isinstance(filename, str) or not isinstance(source_hash, str):
        raise ValueError("The deployment Lambda archive path and source code hash must be known in the saved plan.")
    expected = directory / ".terraform/deploy-function.zip"
    path = directory / filename
    if not path.is_file() or not expected.is_file():
        raise ValueError("The deployment Lambda archive is missing or invalid.")
    if path.resolve(strict=True) != expected.resolve(strict=True) or path.is_symlink():
        raise ValueError("The deployment Lambda plan must use the configured local archive.")
    for resource in plan.get("resource_changes", []):
        if resource["address"] == address:
            change = resource["change"]
            unknown = change.get("after_unknown", {})
            after = change.get("after") or {}
            if (unknown is True or isinstance(unknown, dict) and (unknown.get("filename") or unknown.get("source_code_hash")) or
                    after.get("filename") != filename or after.get("source_code_hash") != source_hash):
                raise ValueError("The deployment Lambda archive path or source code hash is unknown or inconsistent in the saved plan.")
    sha256 = file_digest(path)
    if base64.b64encode(bytes.fromhex(sha256)).decode() != source_hash:
        raise ValueError("The deployment Lambda archive bytes do not match the saved plan's source code hash.")
    return {"path": str(expected), "sha256": sha256}


def ledger_directory(directory):
    ledger = directory / ".trove-plan-ledger"
    ledger.mkdir(mode=0o700, exist_ok=True)
    metadata = ledger.lstat()
    if not stat.S_ISDIR(metadata.st_mode) or metadata.st_uid != os.getuid() or metadata.st_mode & 0o077:
        raise ValueError("The AWS plan ledger must be a private directory owned by the operator.")
    return ledger


def ledger_entry(ledger, identifier, kind):
    if not isinstance(identifier, str) or not re.fullmatch(r"[0-9a-f]{64}", identifier):
        raise ValueError("The saved plan receipt identifier is invalid.")
    return ledger / f"{identifier}.{kind}"


def write_ledger_entry(path, record, mode=0o400):
    # Issue and consumption records are written once, flushed before proceeding,
    # and never removed or overwritten by the wrapper. The link publishes a
    # complete record or none, and fails when the record exists.
    temporary = path.with_name(f".{path.name}.{secrets.token_hex(8)}")
    try:
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
        with os.fdopen(descriptor, "w") as stream:
            json.dump(record, stream)
            stream.flush()
            os.fsync(stream.fileno())
        os.link(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)
    descriptor = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def require_issued_receipt(ledger, receipt, *, permit_consumed=False):
    issue = ledger_entry(ledger, receipt["receipt_id"], "issued")
    consumed = ledger_entry(ledger, receipt["receipt_id"], "consumed")
    if private_file(issue).st_mode & 0o222 or json.loads(issue.read_text()) != receipt:
        raise ValueError("The saved plan receipt does not match its immutable issuance record.")
    if not permit_consumed and (consumed.exists() or consumed.is_symlink()):
        raise ValueError("The saved plan receipt has already been consumed. Create and review a new plan.")


def consume_receipt(ledger, receipt, reason):
    path = ledger_entry(ledger, receipt["receipt_id"], "consumed")
    try:
        write_ledger_entry(path, {"reason": reason})
    except FileExistsError:
        raise ValueError("The saved plan receipt has already been consumed. Create and review a new plan.") from None


def supersede_receipts(ledger, plan_file):
    # Revocation must survive sidecar loss as well as deliberate replanning.
    for issue in ledger.glob("*.issued"):
        private_file(issue)
        record = json.loads(issue.read_text())
        if record["plan"] != str(plan_file):
            continue
        require_issued_receipt(ledger, record, permit_consumed=True)
        consumed = ledger_entry(ledger, record["receipt_id"], "consumed")
        if not (consumed.exists() or consumed.is_symlink()):
            consume_receipt(ledger, record, "superseded")


def strict_json(data):
    def unique(pairs):
        fields = dict(pairs)
        if len(fields) != len(pairs):
            raise ValueError("Ambiguous JSON response.")
        return fields

    def invalid(_):
        raise ValueError("Invalid JSON constant.")

    return json.loads(data, object_pairs_hook=unique, parse_constant=invalid)


def command_json(command, *, env=None):
    return strict_json(subprocess.run(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True).stdout)


def provisioning_identity(environment):
    region = os.environ.get("AWS_REGION")
    if (not isinstance(region, str) or not re.fullmatch(r"[a-z]{2}(?:-[a-z]+)+-[0-9]+", region) or
            os.environ.get("AWS_DEFAULT_REGION") != region):
        raise ValueError("The provisioning session must identify one AWS region.")
    identity = command_json(["aws", "sts", "get-caller-identity", "--region", region, "--output", "json"])
    account = identity["Account"]
    if not re.fullmatch(r"[0-9]{12}", account) or not re.fullmatch(r"[a-z][a-z0-9]{1,15}", environment):
        raise ValueError("The provisioning session account or environment is invalid.")
    role_name = f"trove-{environment}-deployer"
    if not re.fullmatch(rf"arn:aws:sts::{account}:assumed-role/{role_name}/[^/]+", identity["Arn"]):
        raise ValueError("The current AWS session is not the environment provisioning role.")
    return {"account": account, "role": f"arn:aws:iam::{account}:role/{role_name}", "region": region}


def backend_binding(directory, identity, environment, *, env=None):
    env = os.environ if env is None else env
    data_directory = (directory / env.get("TF_DATA_DIR", ".terraform")).resolve(strict=True)
    metadata = json.loads((data_directory / "terraform.tfstate").read_text())
    backend = metadata["backend"]
    config = backend["config"]
    if (backend["type"] != "s3" or config["bucket"] != f"trove-{environment}-tofu-state-{identity['account']}" or
            config["region"] != identity["region"] or config["key"] != f"{directory.name}/terraform.tfstate"):
        raise ValueError("The initialized S3 backend does not identify the provisioning environment and region.")
    # The operator's STS session must also be the backend's credential source.
    overrides = ("access_key", "secret_key", "token", "profile", "role_arn", "assume_role",
                 "assume_role_with_web_identity", "shared_credentials_file", "shared_credentials_files",
                 "shared_config_files", "endpoint", "endpoints", "sts_endpoint", "iam_endpoint",
                 "dynamodb_endpoint", "s3_endpoint", "custom_ca_bundle")
    if any(config.get(name) for name in overrides):
        raise ValueError("The AWS state backend must use the provisioning session and standard service endpoints.")
    workspace_result = subprocess.run(["tofu", f"-chdir={directory}", "workspace", "show"], env=env,
                                      stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True, text=True)
    workspace = workspace_result.stdout.strip()
    if workspace != "default":
        raise ValueError("The AWS state backend must use the default OpenTofu workspace.")
    return {"configuration_sha256": digest_json(backend), "data_directory": str(data_directory),
            "workspace": workspace, "bucket": config["bucket"], "key": config["key"], "region": config["region"]}


def operator_binding(directory, environment):
    identity = provisioning_identity(environment)
    return {"identity": identity, "backend": backend_binding(directory, identity, environment)}


def raw_state_resources(resources):
    """Validate resource blocks before counting their actual state instances."""
    if type(resources) is not list:
        raise ValueError("Unknown stopped resource inventory.")
    seen = set()
    module_component = r'module\.[A-Za-z_][A-Za-z0-9_-]*(?:\[(?:[0-9]+|"(?:[^"\\\r\n]|\\.)*")\])?'
    for resource in resources:
        if (type(resource) is not dict or resource.get("mode") not in ("data", "managed") or
                any(type(resource.get(key)) is not str or re.fullmatch(r"[A-Za-z_][A-Za-z0-9_-]*", resource[key]) is None
                    for key in ("type", "name")) or type(resource.get("instances")) is not list or
                ("module" in resource and (type(resource["module"]) is not str or
                 re.fullmatch(rf"{module_component}(?:\.{module_component})*", resource["module"]) is None)) or
                ("provider" in resource and (type(resource["provider"]) is not str or not resource["provider"]))):
            raise ValueError("Unknown stopped resource inventory.")
        address = (resource.get("module"), resource["mode"], resource["type"], resource["name"])
        if address in seen:
            raise ValueError("Ambiguous stopped resource inventory.")
        seen.add(address)
        indices = set()
        for instance in resource["instances"]:
            if (type(instance) is not dict or ("index_key" in instance and
                    (type(instance["index_key"]) not in (str, int) or
                     type(instance["index_key"]) is int and instance["index_key"] < 0)) or
                    ("attributes" in instance and type(instance["attributes"]) is not dict) or
                    ("schema_version" in instance and (type(instance["schema_version"]) is not int or instance["schema_version"] < 0))):
                raise ValueError("Unknown stopped resource instance.")
            index = instance.get("index_key")
            if index in indices:
                raise ValueError("Ambiguous stopped resource instances.")
            indices.add(index)
    return resources


def cluster_state_evidence(directory, infrastructure_backend, cluster_backend, *, bootstrap_inventory=None, env=None):
    if (infrastructure_backend["key"] != "aws/terraform.tfstate" or
            cluster_backend["key"] != "aws-cluster/terraform.tfstate" or
            infrastructure_backend["workspace"] != "default" or cluster_backend["workspace"] != "default" or
            infrastructure_backend["bucket"] != cluster_backend["bucket"] or
            infrastructure_backend["region"] != cluster_backend["region"]):
        raise ValueError("Cluster state evidence requires separate canonical backends in the default workspace.")
    current = command_json(["tofu", f"-chdir={directory}", "state", "pull"], env=env)
    lineage, serial = current["lineage"], current["serial"]
    if (type(current.get("version")) is not int or current["version"] != 4 or not isinstance(lineage, str) or not lineage.strip() or
            type(serial) is not int or serial < 0 or not isinstance(current.get("resources"), list)):
        raise ValueError("The current cluster state has no known identity, serial or resource inventory.")
    managed = [resource for resource in raw_state_resources(current["resources"])
               if resource["mode"] == "managed" and resource["instances"]]
    if bootstrap_inventory is not None:
        addresses = [f"{resource['type']}.{resource['name']}" for resource in managed]
        if (sorted(addresses) != sorted(bootstrap_inventory) or any(
                "module" in resource or len(resource["instances"]) != 1 or
                not isinstance(resource["instances"][0], dict) or "index_key" in resource["instances"][0] or
                "deposed" in resource["instances"][0] for resource in managed)):
            raise ValueError("Interrupted cluster bootstrap requires independently verified exact targeted bootstrap managed state.")
    elif managed:
        raise ValueError("Removing or reopening the runtime requires an empty managed cluster state.")
    return {"backend": cluster_backend, "state_lineage": lineage, "state_serial": serial,
            "managed_inventory": sorted(bootstrap_inventory or [])}


def verify_infrastructure_identity(plan, binding, environment):
    identity = binding["identity"]
    outputs = plan["planned_values"]["outputs"]
    caller_address = "data.aws_caller_identity.current"
    resources = with_known_data(plan, planned_resources(plan))
    caller = resources[caller_address]["values"]
    for resource in plan.get("resource_changes", []):
        if resource["address"] == caller_address and resource["change"]["actions"] != ["no-op"]:
            raise ValueError("The AWS caller identity read is deferred to apply.")
    role = identity["role"].split("/")[-1]
    if (plan["variables"]["environment"]["value"] != environment or plan["variables"]["region"]["value"] != identity["region"] or
            outputs["region"]["value"] != identity["region"] or caller["account_id"] != identity["account"] or
            outputs["account_id"]["value"] != identity["account"] or
            not re.fullmatch(rf"arn:aws:sts::{identity['account']}:assumed-role/{role}/[^/]+", caller["arn"])):
        raise ValueError("The saved infrastructure plan does not match the current provisioning identity and region.")


def absent_bucket_configuration(aws, bucket, account, operation, api, code):
    result = subprocess.run(aws + ["s3api", operation, "--bucket", bucket, "--expected-bucket-owner", account],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    # AWS CLI 2.44 starts its error text with "aws: [ERROR]: ".
    error = rf"\s*(?:aws: \[ERROR\]: )?An error occurred \({code}\) when calling the {api} operation: [^\r\n]+\s*"
    if (result.returncode not in (254, 255) or result.stdout.strip() or
            not re.fullmatch(error, result.stderr)):
        raise ValueError(f"The bucket must have no existing configuration for {api}; absence could not be verified.")
    return code


def applied_backup_bucket(current, outputs, environment):
    bucket = outputs["backup_bucket"]
    resources = [r for r in current["resources"] if r["mode"] == "managed" and
                 r["type"] == "aws_s3_bucket" and r["name"] == "backups"]
    if (not re.fullmatch(r"[a-z][a-z0-9]{1,15}", environment) or not isinstance(bucket, str) or len(bucket) > 63
            or any(not isinstance(outputs[key], str) or not outputs[key] for key in PERSISTENT_BUCKETS.values())
            or not re.fullmatch(rf"trove-{environment}-backups-[a-z0-9]+", bucket)
            or len({outputs[key] for key in PERSISTENT_BUCKETS.values()}) != len(PERSISTENT_BUCKETS)
            or current["outputs"]["backup_bucket"]["value"] != bucket
            or len(resources) != 1 or "module" in resources[0] or len(resources[0]["instances"]) != 1):
        raise ValueError("Expected one distinct applied environment backup bucket.")
    instance = resources[0]["instances"][0]
    attrs = instance["attributes"]
    if (any(key in instance for key in ("index_key", "deposed", "status")) or
            attrs["id"] != bucket or attrs["bucket"] != bucket or attrs["arn"] != f"arn:aws:s3:::{bucket}"
            or attrs["region"] != outputs["region"] or attrs.get("replication_configuration")):
        raise ValueError("Unexpected applied backup bucket identity.")
    return bucket


def verify_s3_backup_rules(response, *, legacy=False):
    """Translate only the supported S3 fields. Never drop an unknown action or filter."""
    if (not isinstance(response, dict) or set(response) - {"Rules", "TransitionDefaultMinimumObjectSize"} or
            response.get("TransitionDefaultMinimumObjectSize", "all_storage_classes_128K") not in
            ("all_storage_classes_128K", "varies_by_storage_class") or
            not isinstance(response.get("Rules"), list) or len(response["Rules"]) != (2 if legacy else 1)):
        raise ValueError("Unexpected S3 backup lifecycle response.")
    fields = {"AbortIncompleteMultipartUpload": ("abort_incomplete_multipart_upload", "DaysAfterInitiation", "days_after_initiation"),
              "NoncurrentVersionExpiration": ("noncurrent_version_expiration", "NoncurrentDays", "noncurrent_days"),
              "Expiration": ("expiration", "ExpiredObjectDeleteMarker", "expired_object_delete_marker")}
    rules = []
    for item in response["Rules"]:
        if (not isinstance(item, dict) or set(item) - {"ID", "Status", "Filter", *fields}
                or item.get("Filter") not in ({}, {"Prefix": ""})):
            raise ValueError("Unexpected S3 backup lifecycle filter or action.")
        rule = {"id": item.get("ID"), "status": item.get("Status"), "filter": [{}]}
        for key, (block, member, attribute) in fields.items():
            if key in item:
                if not isinstance(item[key], dict) or set(item[key]) != {member}:
                    raise ValueError("Ambiguous S3 backup lifecycle action.")
                rule[block] = [{attribute: item[key][member]}]
        rules.append(rule)
    verify_backup_rules(rules, legacy=legacy)


def artifact_backup_policy(arn, artifacts, keyring):
    return {"Version": "2012-10-17", "Statement": [
        {"Effect": "Allow", "Action": "s3:ListBucket", "Resource": [artifacts, arn]},
        {"Effect": "Allow", "Action": "s3:GetObject", "Resource": artifacts + "/*"},
        {"Effect": "Allow", "Action": ["s3:PutObject", "s3:AbortMultipartUpload"],
         "Resource": [arn + "/artifacts/*", arn + "/keyring-versions/*"]},
        {"Effect": "Allow", "Action": "secretsmanager:DescribeSecret", "Resource": keyring},
    ]}


def backup_retention_evidence(read, replication_absence, current, identity, environment, resources, *, legacy=False,
                              replaced_policy=None):
    """Compare an open runtime with reviewed resources. Legacy observations are for offline review only.

    A plan that updates the bucket policy passes the policy it replaces, which is then the one that must be live.
    """
    outputs = {key: item["value"] for key, item in current["outputs"].items()}
    bucket = applied_backup_bucket(current, outputs, environment)
    arn = f"arn:aws:s3:::{bucket}"
    account, region = identity["account"], identity["region"]
    prefix = f"trove-{environment}"
    iam = f"arn:aws:iam::{account}"
    if (type(legacy) is not bool or not re.fullmatch("[0-9]{12}", account)
            or not re.fullmatch(r"[a-z]{2}(?:-[a-z]+)+-[0-9]+", region)
            or identity["role"] != f"{iam}:role/{prefix}-deployer"
            or outputs["account_id"] != account or outputs["region"] != region or outputs["cluster_name"] != prefix
            or outputs["runtime_enabled"] is not True or outputs["runtime_access_fenced"] is not False
            or resources[BACKUP_BUCKET]["values"]["id"] != bucket or resources[BACKUP_BUCKET]["values"]["arn"] != arn
            or resources[BACKUP_BUCKET]["values"]["bucket"] != bucket or resources[BACKUP_BUCKET]["values"].get("replication_configuration")
            or any(resources[key]["values"]["bucket"] != bucket for key in (BACKUP_LIFECYCLE, BACKUP_VERSIONING, BACKUP_POLICY))):
        raise ValueError("Backup evidence requires the exact open runtime and reviewed bucket.")
    verify_backup_rules(resources[BACKUP_LIFECYCLE]["values"]["rule"], legacy=legacy)
    configuration = resources[BACKUP_VERSIONING]["values"]["versioning_configuration"]
    if len(configuration) != 1 or configuration[0]["status"] != "Enabled":
        raise ValueError("Backup versioning differs from the reviewed configuration.")

    def s3(operation):
        return read("s3api", operation, "--bucket", bucket, "--expected-bucket-owner", account)

    location = s3("get-bucket-location")
    versioning = s3("get-bucket-versioning")
    lifecycle = s3("get-bucket-lifecycle-configuration")
    policy = s3("get-bucket-policy")
    absent = replication_absence(bucket, account)
    actual_region = location.get("LocationConstraint")
    actual_region = {None: "us-east-1", "EU": "eu-west-1"}.get(actual_region, actual_region)
    if (set(location) != {"LocationConstraint"} or actual_region != region or versioning != {"Status": "Enabled"}
            or set(policy) != {"Policy"} or absent != "ReplicationConfigurationNotFoundError"):
        raise ValueError("Backup location, versioning, policy or replication evidence differs.")
    verify_s3_backup_rules(lifecycle, legacy=legacy)
    document = strict_json(policy["Policy"])
    if replaced_policy is None:
        verify_fenced_document(document, "backups", arn, identity["role"], fenced=False, legacy=legacy)
    if document != strict_json(resources[BACKUP_POLICY]["values"]["policy"] if replaced_policy is None else replaced_policy):
        raise ValueError("The live backup bucket policy differs from the reviewed policy.")

    observed = read("eks", "describe-cluster", "--name", prefix)
    if set(observed) != {"cluster"}:
        raise ValueError("Ambiguous backup cluster response.")
    cluster = observed["cluster"]
    if (not isinstance(outputs["cluster_endpoint"], str) or not outputs["cluster_endpoint"].startswith("https://") or
            cluster["arn"] != f"arn:aws:eks:{region}:{account}:cluster/{prefix}" or
            cluster["endpoint"] != outputs["cluster_endpoint"]):
        raise ValueError("Unexpected backup cluster identity.")
    issuer = issuer_name(region, cluster["identity"]["oidc"]["issuer"])
    keyring = resources['aws_secretsmanager_secret.deployment["source-identity-keyring"]']["values"]["arn"]
    artifacts = outputs["artifact_bucket"]
    if (not re.fullmatch(rf"arn:aws:secretsmanager:{re.escape(region)}:{account}:secret:source-identity-keyring-[A-Za-z0-9]{{6}}", keyring)
            or not re.fullmatch(rf"{prefix}-artifacts-[a-z0-9]+", artifacts) or resources["aws_s3_bucket.artifacts"]["values"]["id"] != artifacts):
        raise ValueError("Unexpected artifact backup sources.")
    applied = [r for r in current["resources"] if r["mode"] == "managed" and
               r["type"] == "aws_iam_role" and r["name"] == "workload"]
    if len(applied) != 1 or "module" in applied[0]:
        raise ValueError("Expected one applied workload role inventory.")
    roles = {}
    for workload, service_account in (("trove-db-backup", "trove-db"), ("keycloak-db-backup", "keycloak-db"),
                                      ("artifact-backup", "trove-artifact-backup")):
        role = resources[f'aws_iam_role.workload["{workload}"]']["values"]
        inline = resources[f'aws_iam_role_policy.workload["{workload}"]']["values"]
        name = f"{prefix}-{workload}"
        trust = workload_trust(account, issuer, service_account)
        expected = (artifact_backup_policy(arn, f"arn:aws:s3:::{artifacts}", keyring) if workload == "artifact-backup"
                    else database_backup_policy(arn, service_account, legacy=legacy))
        instances = [item for item in applied[0]["instances"] if item.get("index_key") == workload]
        if (len(instances) != 1 or "deposed" in instances[0] or "status" in instances[0]
                or any(instances[0]["attributes"][key] != role[key] for key in ("arn", "name", "unique_id"))
                or role["name"] != name or role["path"] != "/" or role["arn"] != f"{iam}:role/{name}"
                or role["arn"] != outputs[workload.replace("-", "_") + "_role_arn"]
                or role["permissions_boundary"] != f"{iam}:policy/{prefix}-boundary"
                or strict_json(role["assume_role_policy"]) != trust or inline["name"] != workload or inline["role"] != name
                or strict_json(inline["policy"]) != expected):
            raise ValueError("Unexpected reviewed backup role or permissions.")
        verify_workload_identity(read, account=account, environment=environment, name=name, role_id=role["unique_id"],
                                 trust=trust, policy_name=workload, document=expected)
        roles[workload] = [role["unique_id"], role["arn"], role["permissions_boundary"], trust, expected]
    if len({role[0] for role in roles.values()}) != 3 or s3("get-bucket-location") != location:
        raise ValueError("Unstable backup identity.")
    return {"legacy": legacy, "bucket_sha256": digest_json([account, region, arn, location]),
            "configuration_sha256": digest_json([versioning, lifecycle, absent, document]),
            "workloads_sha256": digest_json(roles)}


def applied_backup_resources(current):
    """Project the canonical infrastructure state into the plan verifier's resource format."""
    resources = {}
    for resource in current["resources"]:
        if resource["mode"] != "managed":
            continue
        address = f"{resource['type']}.{resource['name']}"
        if address not in (BACKUP_BUCKET, BACKUP_LIFECYCLE, BACKUP_VERSIONING, BACKUP_POLICY,
                           "aws_s3_bucket.artifacts", "aws_secretsmanager_secret.deployment",
                           "aws_iam_role.workload", "aws_iam_role_policy.workload"):
            continue
        for instance in resource["instances"]:
            key = instance.get("index_key")
            if key is not None and key not in ("source-identity-keyring", "trove-db-backup", "keycloak-db-backup", "artifact-backup"):
                continue
            target = address if key is None else f'{address}["{key}"]'
            if ("module" in resource or target in resources or "deposed" in instance or "status" in instance or
                    ("index_key" in instance) != (address.endswith((".workload", ".deployment"))) or
                    ("index_key" in instance and key is None)):
                raise ValueError("Ambiguous applied backup resource.")
            resources[target] = {"values": instance["attributes"]}
    return resources


def live_backup_evidence(current, identity, environment, resources, *, replaced_policy=None):
    aws = ["aws", "--region", identity["region"], "--output", "json"]
    return backup_retention_evidence(
        lambda *args: command_json(aws + list(args)),
        lambda bucket, account: absent_bucket_configuration(aws, bucket, account, "get-bucket-replication",
                                                           "GetBucketReplication", "ReplicationConfigurationNotFoundError"),
        current, identity, environment, resources, replaced_policy=replaced_policy)


def requires_backup_readback(plan):
    # The initial creation has no applied bucket or writers. The subsequent
    # refresh and cluster bootstrap can inspect AWS before any CRDs exist.
    changes = plan["output_changes"]
    return (changes["runtime_enabled"]["before"] is True and changes["runtime_enabled"]["after"] is True and
            changes["runtime_access_fenced"]["before"] is False and changes["runtime_access_fenced"]["after"] is False and
            changes["recovery_policy"]["after"]["mode"] == "bounded")


def state_digest(state):
    """Identify a pulled state. OpenTofu writes the check results, and the objects of each, in random order."""
    def unordered(items):
        return sorted(items, key=digest_json) if type(items) is list else items

    results = state.get("check_results")
    if type(results) is list:
        results = [result | {"objects": unordered(result.get("objects"))} for result in results]
    return digest_json(state | {"check_results": unordered(results)})


def runtime_backup_evidence(plan, directory, binding, environment):
    backend = binding["backend"]
    if backend["key"] != "aws/terraform.tfstate" or backend["workspace"] != "default":
        raise ValueError("Backup review requires the canonical default infrastructure workspace.")
    state = ["tofu", f"-chdir={directory}", "state", "pull"]
    current = command_json(state)
    identity = binding["identity"]
    outputs = plan["planned_values"]["outputs"]
    if (type(current["version"]) is not int or current["version"] != 4 or
            not isinstance(current["lineage"], str) or not current["lineage"].strip() or
            type(current["serial"]) is not int or current["serial"] < 0 or
            current["outputs"]["recovery_policy"]["value"] != plan["output_changes"]["recovery_policy"]["before"] or
            any(current["outputs"][key]["value"] != outputs[key]["value"] for key in
                (*PERSISTENT_BUCKETS.values(), "cluster_endpoint", "cluster_name", "account_id", "region",
                 "trove_db_backup_role_arn", "keycloak_db_backup_role_arn", "artifact_backup_role_arn"))):
        raise ValueError("Recovery policy review requires stable applied infrastructure.")
    replaced = next((resource["change"]["before"]["policy"] for resource in plan.get("resource_changes", [])
                     if resource["address"] == BACKUP_POLICY and resource["change"]["actions"] == ["update"]), None)
    evidence = live_backup_evidence(current, identity, environment, planned_resources(plan),
                                    replaced_policy=replaced)
    if state_digest(command_json(state)) != state_digest(current):
        raise ValueError("Applied infrastructure changed during backup inspection.")
    return evidence | {"state_sha256": digest_json([current["lineage"], current["serial"]])}


def live_fence_evidence(outputs, identity, environment, *, expected_policies=None):
    if (outputs.get("account_id") != identity["account"] or outputs.get("region") != identity["region"] or
            outputs.get("runtime_access_fenced") is not True or type(outputs.get("runtime_enabled")) is not bool):
        raise ValueError("Removal requires the applied infrastructure fence in the provisioning environment.")
    aws = ["aws", "--region", identity["region"], "--output", "json"]
    evidence = {}
    if outputs.get("certificate_secret_arn") is not None:
        arn = outputs["certificate_secret_arn"]
        if not re.fullmatch(rf"arn:aws:secretsmanager:{re.escape(identity['region'])}:{identity['account']}:secret:tls-certificate-[A-Za-z0-9]{{6}}", arn):
            raise ValueError("The retained certificate store does not match the provisioning account and region.")
        verify_retained_policy(lambda *args: command_json(aws + list(args)), arn=arn, environment=environment, role_id=None)
        evidence["certificate"] = {"arn": arn, "policy_sha256": digest_json(retained_policy(arn, environment))}
    bucket_names = [outputs.get(output) for output in PERSISTENT_BUCKETS.values()]
    if any(not isinstance(bucket, str) or not bucket for bucket in bucket_names) or len(set(bucket_names)) != len(bucket_names):
        raise ValueError("Removal requires two distinct applied persistent bucket identities.")
    for name, output in PERSISTENT_BUCKETS.items():
        bucket = outputs[output]
        readback = command_json(aws + ["s3api", "get-bucket-policy", "--bucket", bucket,
                                       "--expected-bucket-owner", identity["account"]])
        document = strict_json(readback["Policy"])
        verify_fenced_document(document, name, f"arn:aws:s3:::{bucket}", identity["role"])
        if expected_policies is not None and (bucket, document) != expected_policies[name]:
            raise ValueError(f"The live {name} bucket fence differs from the reviewed plan.")
        evidence[name] = {"bucket": bucket, "policy_sha256": digest_json(document)}
    if outputs["runtime_enabled"]:
        hostname, zone, cluster = (outputs.get(name) for name in ("hostname", "hosted_zone_id", "cluster_name"))
        if (not isinstance(hostname, str) or not hostname or not isinstance(zone, str) or not zone or
                cluster != f"trove-{environment}"):
            raise ValueError("Removal requires the exact applied runtime access identities.")
        hostname = hostname.rstrip(".").lower() + "."
        records = command_json(aws + ["route53", "list-resource-record-sets", "--hosted-zone-id", zone])
        record_sets = records["ResourceRecordSets"]
        if (not isinstance(record_sets, list) or records.get("IsTruncated") or records.get("NextToken") or
                any(record["Name"].rstrip(".").lower() + "." == hostname for record in record_sets)):
            raise ValueError("The runtime hostname must be absent from the live hosted zone before removal.")
        evidence["access"] = {"hostname": hostname, "zone": zone} | absent_deployment_access(identity, environment)
    return evidence


def absent_deployment_access(identity, environment):
    cluster = f"trove-{environment}"
    principal = f"arn:aws:iam::{identity['account']}:role/{cluster}-deploy"
    entries = command_json(["aws", "--region", identity["region"], "--output", "json",
                            "eks", "list-access-entries", "--cluster-name", cluster])
    principals = entries["accessEntries"]
    if (not isinstance(principals, list) or any(not isinstance(value, str) for value in principals) or
            entries.get("nextToken") or entries.get("NextToken") or principal in principals):
        raise ValueError("Automated deployment access must be absent from the live cluster before removal.")
    return {"cluster": cluster, "principal": principal}


def peer_environment(data_dir):
    current = os.environ.get("TF_DATA_DIR")
    if current is None and data_dir is None:
        return None
    if (not current or not data_dir or not Path(current).is_absolute() or not Path(data_dir).is_absolute()
            or Path(current).samefile(data_dir)):
        raise ValueError("The current and peer backend directories must both be absolute and distinct.")
    return dict(os.environ, TF_DATA_DIR=data_dir)


def publisher_creation_evidence(plan, binding, environment):
    if not certificate_persistence_enabled(plan) or not runtime_flag(plan, "runtime_enabled"):
        return None
    role_address = 'aws_iam_role.workload["certificate-publisher"]'
    if not any(resource["address"] == role_address and resource["change"]["actions"] == ["create"]
               for resource in plan.get("resource_changes", [])):
        return None
    arn = plan["variables"]["certificate_secret_arn"]["value"]
    generation = plan["variables"]["certificate_publisher_generation"]["value"]
    store = with_known_data(plan, planned_resources(plan))["data.aws_secretsmanager_secret.certificate[0]"]["values"]
    aws = ["aws", "--region", binding["identity"]["region"], "--output", "json"]
    info = command_json(aws + ["secretsmanager", "describe-secret", "--secret-id", arn])
    tags = info["Tags"]
    live_tags = {tag["Key"]: tag["Value"] for tag in tags}
    active_generation = live_tags.get("ActiveGeneration")
    if (info.get("ARN") != arn or info.get("Name") != "tls-certificate" or "DeletedDate" in info
            or info.get("RotationEnabled", False) is not False or len(live_tags) != len(tags)
            or active_generation == generation
            or active_generation != store["tags"].get("ActiveGeneration")
            or ("ActiveGeneration" in live_tags and not isinstance(active_generation, str))):
        raise ValueError("The live certificate store generation differs from the reviewed publisher creation plan.")
    verify_retained_policy(lambda *args: command_json(aws + list(args)), arn=arn, environment=environment, role_id=None)
    return {"arn": arn, "active_generation": active_generation,
            "policy_sha256": digest_json(retained_policy(arn, environment))}


def absent_load_balancer(outputs, region):
    """Nothing uses the addresses that the preceding fenced plan created, whatever the cluster state records."""
    aws = ["aws", "--region", region, "--output", "json"]
    allocations, vpc = outputs.get("load_balancer_allocation_ids"), outputs.get("vpc_id")
    if (not isinstance(allocations, list) or not allocations or not isinstance(vpc, str) or not vpc or
            any(not isinstance(value, str) or not value for value in allocations)):
        raise ValueError("Reopening requires the applied network and load balancer addresses.")
    response = command_json(aws + ["ec2", "describe-addresses", "--allocation-ids", *allocations])
    addresses = response["Addresses"]
    if (sorted(address["AllocationId"] for address in addresses) != sorted(allocations) or
            any(address.get(key) for address in addresses for key in ("AssociationId", "NetworkInterfaceId", "InstanceId"))):
        raise ValueError("A load balancer address of the fenced runtime is still associated. Remove the load balancer before reopening.")
    response = command_json(aws + ["elbv2", "describe-load-balancers"])
    if response.get("NextMarker") or response.get("NextToken") or any(
            balancer["VpcId"] == vpc for balancer in response["LoadBalancers"]):
        raise ValueError("A load balancer remains in the runtime's network. Remove it before reopening.")
    return {"addresses": sorted(allocations), "vpc": vpc}


def reopening_evidence(plan, directory, binding, environment, *, cluster_data_dir=None):
    """A fenced runtime opens only with an empty cluster state, without a load balancer and with unused archives.

    An empty cluster state alone does not show that the cluster runs nothing.
    Without a load balancer, whatever still runs has no public address. A
    runtime with disposable recovery has no archives.
    """
    import recovery_inventory

    current = command_json(["tofu", f"-chdir={directory}", "state", "pull"])
    outputs = {name: value["value"] for name, value in current["outputs"].items()}
    if outputs.get("runtime_enabled") is not True or outputs.get("runtime_access_fenced") is not True:
        raise ValueError("Reopening requires the applied, fenced runtime.")
    planned = plan["planned_values"]["outputs"]
    generation = planned["archive_generation"]["value"]
    if planned["recovery_policy"]["value"]["mode"] != "disposable":
        if generation is None:
            raise ValueError("Reopening requires a named archive generation.")
        try:
            recovery_inventory.require_empty_archives(environment, applied_backup_bucket(current, outputs, environment),
                                                      binding["identity"]["account"], generation)
        except recovery_inventory.Unanswered as error:
            # Only the message of a plain ValueError is shown.
            raise ValueError(str(error)) from None
    cluster = directory.parent / "aws-cluster"
    cluster_env = peer_environment(cluster_data_dir)
    cluster_backend = backend_binding(cluster, binding["identity"], environment, env=cluster_env)
    return {"state_lineage": current["lineage"], "state_serial": current["serial"], "empty_archive_generation": generation,
            "load_balancer": absent_load_balancer(outputs, binding["identity"]["region"]),
            "cluster": cluster_state_evidence(cluster, binding["backend"], cluster_backend, env=cluster_env)}


def runtime_removal_evidence(plan, directory, binding, environment, *, cluster_data_dir=None):
    if runtime_flag(plan, "runtime_enabled"):
        if not runtime_flag(plan, "runtime_access_fenced") and (
                plan["output_changes"]["runtime_access_fenced"].get("before") is True):
            return reopening_evidence(plan, directory, binding, environment, cluster_data_dir=cluster_data_dir)
        if cluster_data_dir is not None:
            raise ValueError("The cluster peer directory is only used for a disabled runtime or to reopen one.")
        return None
    current = command_json(["tofu", f"-chdir={directory}", "state", "pull"])
    lineage, serial = current["lineage"], current["serial"]
    if not isinstance(lineage, str) or not lineage or type(serial) is not int or serial < 0:
        raise ValueError("The current infrastructure state has no known identity or serial.")
    outputs = {name: value["value"] for name, value in current["outputs"].items()}
    changes = plan["output_changes"]
    names = ["runtime_enabled", "runtime_access_fenced"]
    if outputs.get("runtime_enabled") is True:
        names += ["hostname", "hosted_zone_id", "cluster_name"]
    if certificate_persistence_enabled(plan):
        if outputs.get("certificate_secret_arn") != plan["variables"]["certificate_secret_arn"]["value"]:
            raise ValueError("The applied certificate store differs from the reviewed removal plan.")
        names += ["certificate_secret_arn", "certificate_publisher_generation"]
        if outputs.get("runtime_enabled"):
            names += ["certificate_publisher_role_arn", "certificate_publisher_role_id"]
    for name in names:
        if name not in changes or changes[name].get("before") != outputs.get(name):
            raise ValueError("The applied runtime access identities differ from the reviewed removal plan.")
    resources = planned_resources(plan)
    policies = {}
    for name in PERSISTENT_BUCKETS:
        values = resources[f"aws_s3_bucket_policy.{name}"]["values"]
        policies[name] = (values["bucket"], strict_json(values["policy"]))
    fence = live_fence_evidence(outputs, binding["identity"], environment, expected_policies=policies)
    prior = root_resources((plan.get("prior_state") or {}).get("values", {}))
    # A removal that stopped has cleared the outputs with the hostname and its zone, but the cluster may be left.
    if not outputs["runtime_enabled"] and "aws_eks_cluster.this" in prior:
        fence["access"] = absent_deployment_access(binding["identity"], environment)
    if certificate_persistence_enabled(plan) and (
            outputs.get("runtime_enabled") or 'aws_iam_role.workload["certificate-publisher"]' in prior):
        fence["publisher"] = publisher_removal_identity(plan, outputs, binding["identity"])
    cluster = directory.parent / "aws-cluster"
    cluster_env = peer_environment(cluster_data_dir)
    cluster_backend = backend_binding(cluster, binding["identity"], environment, env=cluster_env)
    return {"state_lineage": lineage, "state_serial": serial, "fence": fence,
            "cluster": cluster_state_evidence(cluster, binding["backend"], cluster_backend, env=cluster_env)}


def publisher_removal_identity(plan, outputs, identity):
    role_address = 'aws_iam_role.workload["certificate-publisher"]'
    prior = root_resources((plan.get("prior_state") or {}).get("values", {}))
    role = prior.get(role_address, {}).get("values", {})
    name, role_id, arn = role.get("name"), role.get("unique_id"), role.get("arn")
    applied = outputs.get("certificate_publisher_role_arn"), outputs.get("certificate_publisher_role_id")
    # A removal that stopped has already cleared both outputs.
    expected = (None, None) if outputs.get("runtime_enabled") is False else (arn, role_id)
    if (not isinstance(name, str) or not name or not re.fullmatch(ROLE_ID_PATTERN, role_id or "")
            or arn != f"arn:aws:iam::{identity['account']}:role/{name}"
            or applied != expected):
        raise ValueError("The applied certificate publisher differs from the reviewed removal identity.")
    live = command_json(["aws", "--region", identity["region"], "--output", "json", "iam", "get-role", "--role-name", name])["Role"]
    if (live.get("RoleName"), live.get("RoleId"), live.get("Arn")) != (name, role_id, arn):
        raise ValueError("The live certificate publisher differs from the reviewed removal identity.")
    return {"arn": arn, "role_id": role_id}


def cluster_publisher_evidence(outputs, identity, environment, generation):
    if environment == "tlsrehearsal" or outputs.get("certificate_publisher_generation") != generation:
        raise ValueError("The cluster candidate does not use the applied trusted publisher generation.")
    aws = ["aws", "--region", identity["region"], "--output", "json"]

    def read(*arguments):
        return command_json(aws + list(arguments))

    cluster = read("eks", "describe-cluster", "--name", outputs["cluster_name"])["cluster"]
    expected = f"arn:aws:eks:{identity['region']}:{identity['account']}:cluster/{outputs['cluster_name']}"
    if cluster.get("arn") != expected or cluster.get("endpoint") != outputs["cluster_endpoint"]:
        raise ValueError("The live EKS issuer does not belong to the applied infrastructure.")
    issuer = issuer_name(identity["region"], cluster["identity"]["oidc"]["issuer"])
    role_id = outputs["certificate_publisher_role_id"]
    arn = verify_identity(read, arn=outputs["certificate_secret_arn"], environment=environment,
                          hostname=outputs["hostname"], generation=generation, issuer=issuer, role_id=role_id)
    if arn != outputs["certificate_publisher_role_arn"]:
        raise ValueError("The live publisher identity differs from the applied infrastructure.")
    return {"generation": generation, "role_id": role_id, "arn": arn, "issuer": issuer}


def verify_cluster_plan(plan, directory, binding, environment, *, teardown, infrastructure_data_dir=None, bootstrap_targets=(),
                        open_public_access=False, close_public_access=False, earlier_site_values=()):
    if plan.get("errored") is not False:
        raise ValueError("The AWS cluster plan is errored or incomplete.")
    identity = binding["identity"]
    variables = plan["variables"]
    infrastructure = directory.parent / "aws"
    # Setup initializes each root in a separate private OpenTofu data directory.
    infrastructure_env = peer_environment(infrastructure_data_dir)
    backend = backend_binding(infrastructure, identity, environment, env=infrastructure_env)
    # terraform_remote_state uses the default workspace in this configuration.
    if (backend["workspace"] != "default" or binding["backend"]["workspace"] != "default" or
            variables["region"]["value"] != identity["region"] or
            variables["state_bucket"]["value"] != backend["bucket"] or
            variables["infrastructure_state_key"]["value"] != backend["key"] or
            backend["key"] != "aws/terraform.tfstate" or binding["backend"]["key"] != "aws-cluster/terraform.tfstate"):
        raise ValueError("The cluster plan does not identify the initialized infrastructure state and separate cluster state.")
    address = "data.terraform_remote_state.infrastructure"
    inference = variables["inference_provider"]["value"] is not None
    allowed = CLUSTER_ROOT_INSTANCES | ({INFERENCE_TEAMS} if inference else set())
    certificate_wiring = "certificate_generation" in variables
    allowed |= CERTIFICATE_CLUSTER_INSTANCES if certificate_wiring else set()
    allowed_data = CLUSTER_DATA | (CERTIFICATE_CLUSTER_DATA if certificate_wiring else set())
    snapshots = [root_resources(plan["planned_values"], inference=inference),
                 root_resources((plan.get("prior_state") or {}).get("values", {}), inference=inference)]

    def authorized(resource):
        return (resource["mode"] == "managed" and resource["address"] in allowed or
                resource["mode"] == "data" and resource["address"] in allowed_data)

    if any(not authorized(resource) for snapshot in snapshots for resource in snapshot.values()):
        raise ValueError("The AWS cluster plan contains unknown resource instances.")
    changes = plan.get("resource_changes", [])
    drift = plan.get("resource_drift", [])
    if (len({resource["address"] for resource in changes}) != len(changes) or
            len({resource["address"] for resource in drift}) != len(drift) or
            any(not authorized(resource) for resource in changes + drift)):
        raise ValueError("The AWS cluster plan contains ambiguous or unknown resource changes.")
    # A destroy plan can retain the remote-state read only in prior_state.
    state = next((snapshot[address]["values"] for snapshot in snapshots if address in snapshot), None)
    if (not state or state["backend"] != "s3" or state.get("workspace") not in (None, "default") or
            state["config"] != {"bucket": backend["bucket"], "key": backend["key"], "region": identity["region"]}):
        raise ValueError("The cluster plan lacks a known infrastructure state read.")
    for resource in plan.get("resource_changes", []):
        if resource["address"] == address and resource["change"]["actions"] != ["no-op"]:
            raise ValueError("The infrastructure state read cannot be deferred to cluster apply.")
    current = command_json(["tofu", f"-chdir={infrastructure}", "state", "pull"], env=infrastructure_env)
    lineage, serial = current["lineage"], current["serial"]
    if not isinstance(lineage, str) or not lineage or type(serial) is not int or serial < 0:
        raise ValueError("The current infrastructure state has no known identity or serial.")
    outputs = {name: value["value"] for name, value in current["outputs"].items()}
    if (outputs.get("account_id") != identity["account"] or outputs.get("region") != identity["region"] or
            outputs.get("runtime_enabled") is not True or type(outputs.get("runtime_access_fenced")) is not bool or
            outputs.get("cluster_name") != f"trove-{environment}" or not outputs.get("cluster_endpoint")):
        raise ValueError("Current infrastructure has no verified, enabled EKS runtime.")
    if outputs["runtime_access_fenced"] is not teardown:
        if teardown:
            raise ValueError("Cluster teardown requires an applied infrastructure access fence.")
        raise ValueError("Current infrastructure is fenced. Cluster installation and updates are blocked.")
    if state["outputs"] != outputs:
        raise ValueError("Current infrastructure outputs differ from the reviewed cluster plan. Create and review a new plan.")
    if not teardown:
        rendered = rendered_site_values(snapshots, outputs, earlier_site_values) if earlier_site_values else None
        verify_cluster_archive_generation(plan, snapshots, outputs, rendered)
        verify_public_access(snapshots, environment, open_public_access, close_public_access, rendered)
    if certificate_wiring and environment != "tlsrehearsal":
        arn = outputs.get("certificate_secret_arn")
        if not isinstance(arn, str) or not re.fullmatch(
                rf"arn:aws:secretsmanager:{re.escape(identity['region'])}:{identity['account']}:secret:tls-certificate-[A-Za-z0-9]{{6}}", arn):
            raise ValueError("The trusted cluster plan requires the independently retained certificate store.")
    if certificate_wiring and environment == "tlsrehearsal" and any(
            outputs.get(name) is not None for name in ("certificate_secret_arn", "certificate_publisher_role_arn",
                                                        "certificate_publisher_role_id", "certificate_publisher_generation")):
        raise ValueError("TLS rehearsal cannot have a trusted publisher identity or store.")
    publisher = None
    generation = variables.get("certificate_generation", {}).get("value")
    if certificate_wiring and not teardown and generation is not None:
        publisher = cluster_publisher_evidence(outputs, identity, environment, generation)
    managed = [resource for resource in changes if resource["mode"] == "managed"]
    if bootstrap_targets and any(resource["address"] not in bootstrap_targets and resource["change"]["actions"] != ["no-op"]
                                 for resource in managed + [item for item in drift if item["mode"] == "managed"]):
        raise ValueError("Targeted bootstrap cannot change a managed resource outside its reviewed targets.")
    bootstrap = None
    if teardown:
        planned, prior = snapshots
        prior_managed = managed_addresses(prior)
        if (managed_addresses(planned) or
                {resource["address"] for resource in managed} != prior_managed or
                any(resource["mode"] == "managed" for resource in drift) or
                any(resource.get("previous_address") or resource.get("deposed") or resource["change"].get("importing") or
                    resource["change"]["actions"] != ["delete"] or resource["change"].get("after") is not None or
                    resource["change"].get("before") != prior[resource["address"]]["values"] for resource in managed)):
            raise ValueError("Cluster teardown may only remove the complete existing managed cluster inventory.")
        if inference and INFERENCE_TEAMS not in prior_managed:
            bootstrap_targets = {"helm_release.argocd", "terraform_data.initial_revision"}
            if not prior_managed or not prior_managed <= bootstrap_targets:
                raise ValueError("Established cluster teardown requires the configured inference marker.")
            # The independent bootstrap targets can complete in either order.
            bootstrap = cluster_state_evidence(directory, backend, binding["backend"], bootstrap_inventory=prior_managed)
    elif any(resource.get("previous_address") or resource.get("deposed") or resource["change"].get("importing") or
             resource["change"]["actions"] not in (["create"], ["update"], ["no-op"])
             for resource in managed + [resource for resource in drift if resource["mode"] == "managed"]):
        raise ValueError("Ordinary cluster setup cannot remove, replace or adopt managed resources.")
    backup = None
    if not teardown and outputs.get("recovery_policy") != {"mode": "disposable", "window_days": None}:
        if type(current.get("version")) is not int or current["version"] != 4:
            raise ValueError("Unknown infrastructure state format for backup review.")
        backup = live_backup_evidence(current, identity, environment, applied_backup_resources(current))
    return {"backend": backend, "state_lineage": lineage, "state_serial": serial, "outputs_sha256": digest_json(outputs),
            "backup_retention": backup,
            "interrupted_bootstrap": bootstrap, "publisher": publisher,
            "fence": live_fence_evidence(outputs, identity, environment) if teardown else None}


def operator_plan(args):
    directory = Path(args.configuration).resolve(strict=True)
    expected_root = "aws-cluster" if args.mode in ("cluster", "cluster-teardown") else "aws"
    if directory != (Path(__file__).resolve().parents[1] / "terraform" / expected_root).resolve(strict=True):
        raise ValueError("The AWS operator requires the canonical configuration in its own checkout.")
    candidate = directory / args.plan_file
    plan_file = candidate.parent.resolve(strict=True) / candidate.name
    # Serialize operations that share either an output directory or the AWS
    # configuration and its generated Lambda archive. No lock files persist.
    with ExitStack() as locks:
        for path in sorted({directory, plan_file.parent} | ({directory.parent / "aws"} if directory.name == "aws-cluster" else set())):
            descriptor = os.open(path, os.O_RDONLY)
            locks.callback(os.close, descriptor)
            try:
                fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise ValueError("Another saved-plan operation is using this configuration or output directory.") from None
        return operator_plan_locked(args, directory, plan_file)


def operator_plan_locked(args, directory, plan_file):
    receipt_file = plan_file.with_name(plan_file.name + ".trove-receipt")
    environment = os.environ.get("TROVE_ENVIRONMENT") or "dev"
    cluster = args.mode in ("cluster", "cluster-teardown")
    # Ignore injected options for the planning, state and workspace reads.
    for name in list(os.environ):
        if name == "TF_CLI_ARGS" or name.startswith("TF_CLI_ARGS_"):
            os.environ.pop(name)
    binding = operator_binding(directory, environment)
    base = {"configuration": str(directory), "configuration_sha256": configuration_digest(directory),
            "environment": environment, "mode": args.mode, "plan": str(plan_file),
            "operator": binding, "desired_policy": args.desired_policy}
    tofu = ["tofu", f"-chdir={directory}"]
    os.umask(0o077)
    ledger = ledger_directory(directory)

    def removal_evidence(plan):
        return runtime_removal_evidence(plan, directory, binding, environment, cluster_data_dir=args.cluster_data_dir)

    def cluster_evidence(plan):
        return verify_cluster_plan(plan, directory, binding, environment, teardown=args.mode == "cluster-teardown",
                                   infrastructure_data_dir=args.infrastructure_data_dir, bootstrap_targets=bootstrap_targets,
                                   open_public_access=args.open_public_access, close_public_access=args.close_public_access,
                                   earlier_site_values=recorded_site_values(args.earlier_site_values))

    status = 0
    if args.operator == "plan":
        expected_refresh, bootstrap_targets = validate_planning_arguments(args.arguments, directory, plan_file, mode=args.mode)
        explicit = explicit_variable_files(args.arguments, directory)
        arguments_sha256 = digest_json(args.arguments)
        inputs = variable_inputs(directory, explicit)
        if receipt_file.exists() or receipt_file.is_symlink():
            private_file(receipt_file)
            old = json.loads(receipt_file.read_text())
            if old.get("plan") != str(plan_file):
                raise ValueError("The previous saved-plan receipt identifies a different output path.")
            require_issued_receipt(ledger, old, permit_consumed=True)
            receipt_file.unlink()
        supersede_receipts(ledger, plan_file)
        previous = private_file(plan_file) if plan_file.exists() or plan_file.is_symlink() else None
        status = subprocess.run(tofu + args.arguments).returncode
        detailed = any(option in ("-detailed-exitcode", "--detailed-exitcode", "-detailed-exitcode=true", "--detailed-exitcode=true")
                       for option in args.arguments)
        if status != 0 and not (status == 2 and detailed):
            return status
        current = private_file(plan_file)
        if previous and (previous.st_ino, previous.st_mtime_ns, previous.st_ctime_ns) == (current.st_ino, current.st_mtime_ns, current.st_ctime_ns):
            raise ValueError("The planning invocation did not write a new saved plan.")
        identifier = secrets.token_hex(32)
    else:
        private_file(receipt_file)
        raw_receipt = receipt_file.read_bytes()
        if args.approved_receipt_sha256 is not None and hashlib.sha256(raw_receipt).hexdigest() != args.approved_receipt_sha256:
            raise ValueError("The saved plan receipt differs from the setup approval.")
        receipt = json.loads(raw_receipt)
        require_issued_receipt(ledger, receipt)
        expected_refresh = receipt["refresh_only"]
        bootstrap_targets = receipt["bootstrap_targets"]
        if (type(expected_refresh) is not bool or bootstrap_targets not in ([], ["helm_release.argocd"],
                ["helm_release.argocd", "terraform_data.initial_revision"]) or
                bootstrap_targets and (args.mode != "cluster" or expected_refresh)):
            raise ValueError("The saved plan receipt is invalid.")
        explicit = [entry["path"] for entry in receipt["variable_inputs"]["explicit"]]
        inputs = variable_inputs(directory, explicit)
        arguments_sha256 = receipt["planning_arguments_sha256"]
        identifier = receipt["receipt_id"]
    private_file(plan_file)
    record = base | {"plan_sha256": file_digest(plan_file), "refresh_only": expected_refresh,
                     "receipt_id": identifier, "variable_inputs": inputs, "planning_arguments_sha256": arguments_sha256,
                     "bootstrap_targets": bootstrap_targets}
    if args.operator == "apply" and any(receipt.get(key) != value for key, value in record.items()):
        raise ValueError("The saved plan or its variable inputs do not match its private validation receipt. Create and review a new plan.")
    shown = subprocess.run(tofu + ["show", "-json", str(plan_file)], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True)
    plan = strict_json(shown.stdout)
    if cluster:
        record["infrastructure"] = cluster_evidence(plan)
    else:
        if expected_refresh != refreshes_only(plan):
            raise ValueError("The saved plan refresh mode does not match the planning invocation.")
        verify_infrastructure_identity(plan, binding, environment)
        verify_runtime_plan(plan, setup=args.mode == "setup", policy_change=args.mode == "policy-change",
                            desired_policy=args.desired_policy, operator=True)
        if args.mode == "policy-change" or requires_backup_readback(plan):
            record["backup_retention"] = runtime_backup_evidence(plan, directory, binding, environment)
        record["archive"] = archive_binding(plan, directory)
        record["removal_fence"] = removal_evidence(plan)
        record["publisher_creation_fence"] = publisher_creation_evidence(plan, binding, environment)
    record["planned_variables_sha256"] = digest_json(plan["variables"])
    if (file_digest(plan_file) != record["plan_sha256"] or configuration_digest(directory) != record["configuration_sha256"] or
            variable_inputs(directory, explicit) != inputs or operator_binding(directory, environment) != binding):
        raise ValueError("The saved plan, configuration or variable inputs changed during validation.")
    if args.operator == "plan":
        write_ledger_entry(ledger_entry(ledger, identifier, "issued"), record)
        write_ledger_entry(receipt_file, record, 0o600)
        print("AWS saved plan verified and receipt recorded.", flush=True)
        return status
    if receipt != record:
        raise ValueError("The saved plan's variables, runtime or archive do not match its issuance record.")
    # Persist consumption before invoking apply, even if the child fails or is
    # interrupted. Restoring the original sidecar cannot undo the ledger entry.
    consume_receipt(ledger, receipt, "apply")
    receipt_file.unlink()
    if (file_digest(plan_file) != record["plan_sha256"] or configuration_digest(directory) != record["configuration_sha256"] or
            variable_inputs(directory, explicit) != inputs or operator_binding(directory, environment) != binding):
        raise ValueError("The saved plan, configuration or variable inputs changed immediately before apply.")
    if cluster:
        if cluster_evidence(plan) != record["infrastructure"]:
            raise ValueError("The infrastructure changed immediately before cluster apply.")
    elif archive_binding(plan, directory) != record["archive"]:
        raise ValueError("The deployment Lambda archive changed immediately before apply.")
    if "backup_retention" in record and runtime_backup_evidence(plan, directory, binding, environment) != record["backup_retention"]:
        raise ValueError("Backup protection changed immediately before infrastructure apply.")
    if not cluster and removal_evidence(plan) != record["removal_fence"]:
        raise ValueError("The applied infrastructure or live fence changed immediately before removal.")
    if not cluster and publisher_creation_evidence(plan, binding, environment) != record["publisher_creation_fence"]:
        raise ValueError("The live certificate store fence changed immediately before publisher creation.")
    print("AWS saved plan and receipt verified.", flush=True)
    options = ["-input=false", "-lock-timeout=60s"] if args.approved_receipt_sha256 is not None else []
    return subprocess.run(tofu + ["apply", *options, str(plan_file)]).returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("runtime", "setup", "policy-change", "cluster", "cluster-teardown"), default="runtime",
                        help="Setup permits only ordinary, non-destructive provisioning changes.")
    parser.add_argument("--operator", choices=("plan", "apply"))
    parser.add_argument("--configuration")
    parser.add_argument("--plan-file")
    parser.add_argument("--infrastructure-data-dir")
    parser.add_argument("--cluster-data-dir")
    parser.add_argument("--approved-receipt-sha256")
    parser.add_argument("--open-public-access", action="store_true",
                        help="set only by setup_aws_environment.py after it checked the activation evidence")
    parser.add_argument("--close-public-access", action="store_true", help="permit a cluster plan that stops the consumers")
    parser.add_argument("--earlier-site-values", type=Path,
                        help="set only by setup_aws_environment.py: the site values that an interrupted apply can have left in the root")
    parser.add_argument("--desired-policy", type=json.loads)
    parser.add_argument("arguments", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    try:
        if (args.mode == "policy-change") != (args.desired_policy is not None):
            raise ValueError("Policy-change requires an explicit desired recovery policy; other modes cannot set one.")
        if args.infrastructure_data_dir is not None and args.mode not in ("cluster", "cluster-teardown"):
            raise ValueError("The infrastructure peer directory requires a cluster operation.")
        if args.cluster_data_dir is not None and args.mode != "runtime":
            raise ValueError("The cluster peer directory requires a runtime operation.")
        if args.mode in ("cluster", "cluster-teardown") or args.cluster_data_dir is not None:
            if not args.operator:
                raise ValueError("Separate backend directories require an operator plan or apply.")
            peer_environment(args.infrastructure_data_dir if args.cluster_data_dir is None else args.cluster_data_dir)
        if (args.open_public_access or args.close_public_access or args.earlier_site_values) and (args.mode != "cluster" or not args.operator):
            raise ValueError("Public access and site values belong to an operator plan or apply of the cluster.")
        if args.approved_receipt_sha256 is not None and args.operator != "apply":
            raise ValueError("Only apply accepts an approved receipt digest.")
        if args.operator:
            if not args.configuration or not args.plan_file:
                raise ValueError("The operator requires a configuration and saved-plan path.")
            return operator_plan(args)
        verify_runtime_plan(strict_json(sys.stdin.read()), setup=args.mode == "setup", policy_change=args.mode == "policy-change",
                            desired_policy=args.desired_policy)
    except (AttributeError, LookupError, StopIteration, TypeError, ValueError, OSError, subprocess.CalledProcessError) as error:
        # JSON may contain sensitive infrastructure values. Report only the
        # known validation message or a generic malformed-plan error.
        message = str(error) if type(error) is ValueError else "The AWS plan is missing required validation evidence."
        print(f"AWS infrastructure plan rejected: {message}", file=sys.stderr)
        return 1
    print("AWS infrastructure plan verified.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
