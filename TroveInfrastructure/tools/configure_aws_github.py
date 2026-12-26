#!/usr/bin/env python3
# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Check and configure a protected GitHub deployment environment.

Run through aws/account/aws-operator.sh. The default checks the environment,
role trust and settings. --apply reconciles the role secret and site variables.
For a new environment, --create-environment with explicit reviewers and refs
allows the approved first-time protection setup. Existing protection is never
replaced. Repository-wide settings are managed separately by an administrator.
"""

import argparse
import json
import os
import re
import subprocess
import sys

import repeated_reads


# The environment secret that holds the deployment role ARN. Only its name is ever printed.
ROLE_SETTING = "AWS_DEPLOY_ROLE_ARN"


class Refused(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Refused(message)


def command(arguments, *, stdin=None, read=True):
    try:
        result = repeated_reads.run(arguments, input=stdin, capture_output=True,
                                    text=True, timeout=60, check=False)
    except repeated_reads.Unanswered as error:
        raise Refused(str(error)) from None
    except (OSError, subprocess.TimeoutExpired):
        raise Refused(f"{arguments[0]} command unavailable") from None
    require(result.returncode == 0, f"{arguments[0]} command failed")
    if read:
        try:
            return json.loads(result.stdout)
        except ValueError:
            raise Refused(f"Invalid {arguments[0]} response") from None


def verify_role(environment, account, region, repository):
    require(os.environ.get("TROVE_ENVIRONMENT") == environment and os.environ.get("AWS_REGION") == region
            and os.environ.get("AWS_DEFAULT_REGION") == region
            and os.environ.get("AWS_CONFIG_FILE") == os.environ.get("AWS_SHARED_CREDENTIALS_FILE") == "/dev/null"
            and bool(os.environ.get("AWS_SESSION_TOKEN")), "Run through the matching provisioning operator wrapper")
    aws = ["aws", "--region", region, "--output", "json", "--no-cli-pager"]
    identity = command(aws + ["sts", "get-caller-identity"])
    require(identity.get("Account") == account and str(identity.get("Arn", "")).startswith(
        f"arn:aws:sts::{account}:assumed-role/trove-{environment}-deployer/"), "Unexpected provisioning identity")
    role_name = f"trove-{environment}-github-deploy"
    role = command(aws + ["iam", "get-role", "--role-name", role_name]).get("Role", {})
    arn = f"arn:aws:iam::{account}:role/{role_name}"
    require(role.get("Arn") == arn and role.get("RoleName") == role_name, "Unexpected GitHub deployment role")
    expected = {
        "Effect": "Allow",
        "Principal": {"Federated": f"arn:aws:iam::{account}:oidc-provider/token.actions.githubusercontent.com"},
        "Action": "sts:AssumeRoleWithWebIdentity",
        "Condition": {"StringEquals": {
            "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
            "token.actions.githubusercontent.com:sub": f"repo:{repository}:environment:{environment}",
        }},
    }
    trust = role.get("AssumeRolePolicyDocument", {})
    require(trust.get("Version") == "2012-10-17" and trust.get("Statement") == [expected],
            "GitHub role trust differs from the account setup template")
    inline = command(aws + ["iam", "list-role-policies", "--role-name", role_name])
    attached = command(aws + ["iam", "list-attached-role-policies", "--role-name", role_name])
    require(inline.get("PolicyNames") == ["invoke-deploy"] and attached.get("AttachedPolicies") == [],
            "Unexpected GitHub deployment role policies")
    permission = command(aws + ["iam", "get-role-policy", "--role-name", role_name,
                                "--policy-name", "invoke-deploy"]).get("PolicyDocument", {})
    require(permission.get("Version") == "2012-10-17" and permission.get("Statement") == [{
        "Effect": "Allow", "Action": "lambda:InvokeFunction",
        "Resource": f"arn:aws:lambda:{region}:{account}:function:trove-{environment}-deploy",
    }], "GitHub deployment role permissions differ from the account setup template")
    return arn


def verify_environment(repository, environment):
    api = ["gh", "api", "--hostname", "github.com", "--method", "GET"]
    path = f"repos/{repository}/environments/{environment}"
    result = command(api + [path])
    require(result.get("name") == environment, "Unexpected GitHub environment")
    rules = result.get("protection_rules") or []
    require(any(rule.get("type") == "required_reviewers" and rule.get("reviewers") for rule in rules),
            "Configure required reviewers for the GitHub environment first")
    policy = result.get("deployment_branch_policy") or {}
    if policy.get("protected_branches") is True:
        branches = command(api + [f"repos/{repository}/branches?protected=true&per_page=1"])
        require(any(branch.get("protected") is True for branch in branches), "No protected deployment branch exists")
    elif policy.get("custom_branch_policies") is True:
        selected = command(api + [path + "/deployment-branch-policies?per_page=100"])
        patterns = selected.get("branch_policies") or []
        require(0 < len(patterns) == selected.get("total_count")
                and all(isinstance(item.get("name"), str) and re.match(r"^[A-Za-z0-9]", item["name"])
                        for item in patterns), "Configure restricted deployment refs for the GitHub environment first")
    else:
        raise Refused("Configure the GitHub environment deployment branch policy first")


def prepare_environment(repository, environment, reviewers, refs, *, apply):
    require(bool(reviewers) and bool(refs), "Provide the reviewed GitHub reviewers and deployment refs")
    require(all(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]*", reviewer) for reviewer in reviewers), "Invalid reviewer login")
    require(all(kind in ("branch", "tag") and re.match(r"^[A-Za-z0-9]", name) for kind, name in refs),
            "Invalid deployment ref policy")
    require(len(set(reviewers)) == len(reviewers) and len({tuple(ref) for ref in refs}) == len(refs),
            "Duplicate protection settings")
    api = ["gh", "api", "--hostname", "github.com"]
    path = f"repos/{repository}/environments/{environment}"
    expected_reviewers = []
    for login in reviewers:
        user = command(api + ["--method", "GET", f"users/{login}"])
        require(user.get("login", "").casefold() == login.casefold() and type(user.get("id")) is int,
                "Unexpected GitHub reviewer identity")
        expected_reviewers.append({"type": "User", "id": user["id"]})
    listing = command(api + ["--method", "GET", f"repos/{repository}/environments?per_page=100"])
    environments = listing.get("environments") or []
    require(len(environments) == listing.get("total_count"), "GitHub environment inventory incomplete")
    found = [item for item in environments if str(item.get("name", "")).casefold() == environment.casefold()]
    require(len(found) <= 1 and (not found or found[0]["name"] == environment),
            "Ambiguous or differently-cased GitHub environment")
    if not found:
        print(f"Create protected environment {environment} with reviewers {', '.join(reviewers)}")
        if not apply:
            print("Deployment refs: " + ", ".join(f"{kind}:{name}" for kind, name in refs))
            return False
        command(api + ["--method", "PUT", path, "--input", "-"], stdin=json.dumps({
            "reviewers": expected_reviewers,
            "deployment_branch_policy": {"protected_branches": False, "custom_branch_policies": True},
        }), read=False)
    result = command(api + ["--method", "GET", path])
    rules = result.get("protection_rules") or []
    actual_reviewers = [(entry.get("type"), entry.get("reviewer", {}).get("id")) for rule in rules
                        if rule.get("type") == "required_reviewers" for entry in rule.get("reviewers", [])]
    require(result.get("name") == environment and sorted(actual_reviewers) == sorted(
        (entry["type"], entry["id"]) for entry in expected_reviewers)
        and (result.get("deployment_branch_policy") or {}).get("custom_branch_policies") is True,
        "Existing GitHub protection differs; review it separately")
    policy_path = path + "/deployment-branch-policies"
    listing = command(api + ["--method", "GET", policy_path + "?per_page=100"])
    policies = listing.get("branch_policies") or []
    actual_refs = {(item.get("type", "branch"), item.get("name")) for item in policies}
    expected_refs = {tuple(ref) for ref in refs}
    require(len(policies) == listing.get("total_count") == len(actual_refs) and actual_refs <= expected_refs,
            "Existing GitHub deployment refs differ; review them separately")
    missing = sorted(expected_refs - actual_refs)
    if missing:
        print("Deployment refs to add: " + ", ".join(f"{kind}:{name}" for kind, name in missing))
        if not apply:
            return False
        for kind, name in missing:
            command(api + ["--method", "POST", policy_path, "--input", "-"],
                    stdin=json.dumps({"type": kind, "name": name}), read=False)
        listing = command(api + ["--method", "GET", policy_path + "?per_page=100"])
        policies = listing.get("branch_policies") or []
        require(len(policies) == listing.get("total_count") == len(expected_refs) and
                {(item.get("type", "branch"), item.get("name")) for item in policies} == expected_refs,
                "GitHub deployment refs did not reconcile")
    return True


def settings(repository, environment):
    target = ["--repo", f"github.com/{repository}", "--env", environment]
    secrets = command(["gh", "secret", "list", *target, "--json", "name"])
    variables = command(["gh", "variable", "list", *target, "--json", "name,value"])
    return {item["name"] for item in secrets}, {item["name"]: item["value"] for item in variables}


def configure(environment, account, region, repository, hostname, *, apply, create=False, reviewers=(), refs=()):
    require(re.fullmatch(r"[a-z][a-z0-9]{1,15}", environment) is not None, "Invalid environment name")
    require(re.fullmatch(r"[0-9]{12}", account) is not None, "Invalid account number")
    require(re.fullmatch(r"[a-z]{2}(?:-[a-z]+)+-[0-9]+", region) is not None, "Invalid region")
    require(re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository) is not None, "Invalid repository")
    require(re.fullmatch(r"(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z0-9-]+", hostname) is not None,
            "Invalid hostname")
    arn = verify_role(environment, account, region, repository)
    if create and not prepare_environment(repository, environment, reviewers, refs, apply=apply):
        print("After protection is established, set AWS_DEPLOY_ROLE_ARN from the verified role and reconcile "
              f"AWS_REGION={region}, TROVE_HOSTNAME={hostname}")
        return False
    verify_environment(repository, environment)
    expected = {"AWS_REGION": region, "TROVE_HOSTNAME": hostname}
    names, variables = settings(repository, environment)
    changed = [name for name, value in expected.items() if variables.get(name) != value]
    print(f"GitHub environment {repository}/{environment}: protected; AWS role trust verified")
    print(f"{ROLE_SETTING}: {'present; value cannot be read' if ROLE_SETTING in names else 'missing'}")
    print("Variables to reconcile: " + (", ".join(changed) or "none"))
    if not apply:
        return not changed and ROLE_SETTING in names
    target = ["--repo", f"github.com/{repository}", "--env", environment]
    # GitHub never exposes the existing encrypted secret value. An explicit
    # setup apply sets the exact ARN again instead of inferring it from presence.
    command(["gh", "secret", "set", ROLE_SETTING, *target], stdin=arn, read=False)
    for name in changed:
        command(["gh", "variable", "set", name, *target], stdin=expected[name], read=False)
    verify_environment(repository, environment)
    names, variables = settings(repository, environment)
    require(ROLE_SETTING in names and all(variables.get(name) == value for name, value in expected.items()),
            "GitHub environment settings did not reconcile")
    print("Role secret and site variables configured; verify OIDC in an approved deployment run")
    return True


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--environment", required=True)
    parser.add_argument("--account", required=True)
    parser.add_argument("--region", required=True)
    parser.add_argument("--repository", required=True)
    parser.add_argument("--hostname", required=True)
    parser.add_argument("--create-environment", action="store_true", help="Prepare a new protected environment")
    parser.add_argument("--reviewer", action="append", default=[], help="Required reviewer login for initial setup")
    parser.add_argument("--deployment-ref", nargs=2, metavar=("TYPE", "NAME"), action="append", default=[],
                        help="Reviewed deployment branch or tag policy for initial setup")
    parser.add_argument("--apply", action="store_true", help="Set the role secret and environment variables")
    args = parser.parse_args(arguments)
    try:
        require(args.create_environment or not (args.reviewer or args.deployment_ref),
                "Protection settings require --create-environment")
        return 0 if configure(args.environment, args.account, args.region, args.repository, args.hostname,
                              apply=args.apply, create=args.create_environment, reviewers=args.reviewer,
                              refs=args.deployment_ref) else 1
    except (Refused, TypeError, KeyError, AttributeError) as error:
        print(str(error) if isinstance(error, Refused) else "Unexpected configuration response", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
