# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Render and verify the retained certificate publisher identity policy."""

import argparse
import hashlib
import json
import re

GENERATION_PATTERN = r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}"
ROLE_ID_PATTERN = r"AROA[A-Z0-9]{17}"
# activeDeadlineSeconds of a publisher Job: ten minutes for reads that do not agree yet and two for its start and its work.
JOB_DEADLINE = 720
ACTIONS = [
    "secretsmanager:DescribeSecret", "secretsmanager:ListSecretVersionIds",
    "secretsmanager:GetSecretValue", "secretsmanager:PutSecretValue",
    "secretsmanager:UpdateSecretVersionStage",
]


def publisher_role_name(environment, generation, issuer):
    identity = hashlib.sha256(f"{generation}:{issuer}".encode()).hexdigest()[:32]
    return f"trove-{environment}-certpub-{identity}"


def issuer_name(region, url):
    if not isinstance(url, str) or not re.fullmatch(
            rf"https://oidc\.eks\.{re.escape(region)}\.amazonaws\.com/id/[A-Za-z0-9]+", url):
        raise ValueError("Unexpected EKS OIDC issuer.")
    return url.removeprefix("https://")


def retained_policy(arn, environment, role_id=None):
    if (not re.fullmatch(r"[a-z][a-z0-9]{1,15}", environment)
            or environment == "tlsrehearsal"
            or not re.fullmatch(r"arn:aws:secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:tls-certificate-[a-zA-Z0-9]{6}", arn)
            or (role_id is not None and not re.fullmatch(ROLE_ID_PATTERN, role_id))):
        raise ValueError("Expected the approved trusted environment, exact store and IAM role ID.")
    account = arn.split(":")[4]
    condition = {"ArnNotEquals": {"aws:PrincipalArn": f"arn:aws:iam::{account}:role/trove-{environment}-deployer"}}
    if role_id is not None:
        # The unique IAM role ID, unlike its name or ARN, cannot be reused
        # after role deletion. For assumed-role sessions aws:userid is ID:name.
        condition["StringNotLike"] = {"aws:userid": role_id + ":*"}
    return {"Version": "2012-10-17", "Statement": [{
        "Sid": "FenceCertificateStore", "Effect": "Deny", "Principal": "*",
        "Action": "secretsmanager:*", "Resource": arn, "Condition": condition,
    }]}


def publisher_policy(arn, environment, hostname, generation):
    return {"Version": "2012-10-17", "Statement": [{
        "Effect": "Allow", "Action": ACTIONS, "Resource": arn,
        "Condition": {
            "StringEquals": {
                "aws:ResourceTag/Environment": environment,
                "aws:ResourceTag/Hostname": hostname,
                "aws:ResourceTag/managed-by": "external-secrets",
                "aws:ResourceTag/ActiveGeneration": generation,
            },
            "StringLike": {"aws:ResourceTag/BootstrapIntent": [
                f"registered:{generation}:*:empty", f"registered:{generation}:*:ready",
            ]},
        },
    }]}


def workload_trust(account, issuer, service_account):
    return {"Version": "2012-10-17", "Statement": [{
        "Effect": "Allow", "Action": "sts:AssumeRoleWithWebIdentity",
        "Principal": {"Federated": f"arn:aws:iam::{account}:oidc-provider/{issuer}"},
        "Condition": {"StringEquals": {
            issuer + ":sub": f"system:serviceaccount:trove:{service_account}",
            issuer + ":aud": "sts.amazonaws.com",
        }},
    }]}


def publisher_trust(account, issuer):
    return workload_trust(account, issuer, "trove-certificate-publisher")


def verify_identity(read, *, arn, environment, hostname, generation, issuer, role_id):
    """Read the exact role and its only identity policy. Return the expected ARN."""
    account = arn.split(":")[4]
    name = publisher_role_name(environment, generation, issuer)
    return verify_workload_identity(read, account=account, environment=environment, name=name, role_id=role_id,
                                    trust=publisher_trust(account, issuer), policy_name="certificate-publisher",
                                    document=publisher_policy(arn, environment, hostname, generation))


def verify_workload_identity(read, *, account, environment, name, role_id, trust, policy_name, document):
    role_arn = f"arn:aws:iam::{account}:role/{name}"
    response = read("iam", "get-role", "--role-name", name)
    if set(response) != {"Role"}:
        raise ValueError("Ambiguous workload role response.")
    role = response["Role"]
    inline = read("iam", "list-role-policies", "--role-name", name, "--no-paginate")
    attached = read("iam", "list-attached-role-policies", "--role-name", name, "--no-paginate")
    policy = read("iam", "get-role-policy", "--role-name", name, "--policy-name", policy_name)
    if (role.get("Arn") != role_arn or role.get("RoleName") != name or role.get("Path") != "/"
            or role.get("RoleId") != role_id or not re.fullmatch(ROLE_ID_PATTERN, role_id or "")
            or role.get("AssumeRolePolicyDocument") != trust
            or role.get("PermissionsBoundary", {}).get("PermissionsBoundaryType", "Policy") != "Policy"
            or role.get("PermissionsBoundary", {}).get("PermissionsBoundaryArn") !=
            f"arn:aws:iam::{account}:policy/trove-{environment}-boundary"
            or set(inline) != {"PolicyNames", "IsTruncated"} or set(attached) != {"AttachedPolicies", "IsTruncated"}
            or inline.get("PolicyNames") != [policy_name] or inline.get("IsTruncated") is not False
            or attached.get("AttachedPolicies") != [] or attached.get("IsTruncated") is not False
            or set(policy) != {"RoleName", "PolicyName", "PolicyDocument"}
            or policy.get("RoleName") != name or policy.get("PolicyName") != policy_name
            or policy.get("PolicyDocument") != document):
        raise ValueError("The workload role, trust or exact permissions differ.")
    return role_arn


def verify_retained_policy(read, *, arn, environment, role_id):
    policy = read("secretsmanager", "get-resource-policy", "--secret-id", arn)
    if (policy.get("ARN") != arn or policy.get("Name") != "tls-certificate"
            or json.loads(policy.get("ResourcePolicy") or "null") != retained_policy(arn, environment, role_id)):
        raise ValueError("The independently retained certificate store fence differs.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arn", required=True)
    parser.add_argument("--environment", required=True)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--publisher-role-id")
    mode.add_argument("--closed", action="store_true")
    args = parser.parse_args()
    try:
        print(json.dumps(retained_policy(args.arn, args.environment, args.publisher_role_id), indent=2))
    except ValueError as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
