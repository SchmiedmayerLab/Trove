# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import contextlib
import io
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import configure_aws_github as configuration  # noqa: E402


ACCOUNT = "111122223333"
ENVIRONMENT = "staging"
REGION = "us-west-2"
REPOSITORY = "Example/Trove"
HOSTNAME = "staging.trove.example.org"
ROLE = f"arn:aws:iam::{ACCOUNT}:role/trove-{ENVIRONMENT}-github-deploy"
ROLE_NAME = f"trove-{ENVIRONMENT}-github-deploy"
WRAPPER = {
    "TROVE_ENVIRONMENT": ENVIRONMENT, "AWS_REGION": REGION, "AWS_DEFAULT_REGION": REGION,
    "AWS_CONFIG_FILE": "/dev/null", "AWS_SHARED_CREDENTIALS_FILE": "/dev/null", "AWS_SESSION_TOKEN": "fixture",
}


class Fixture:
    def __init__(self):
        self.identity = {"Account": ACCOUNT, "Arn": f"arn:aws:sts::{ACCOUNT}:assumed-role/trove-{ENVIRONMENT}-deployer/fixture"}
        self.role = {"Role": {"Arn": ROLE, "RoleName": ROLE_NAME, "AssumeRolePolicyDocument": {
            "Version": "2012-10-17", "Statement": [{
                "Effect": "Allow", "Principal": {"Federated": f"arn:aws:iam::{ACCOUNT}:oidc-provider/token.actions.githubusercontent.com"},
                "Action": "sts:AssumeRoleWithWebIdentity", "Condition": {"StringEquals": {
                    "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
                    "token.actions.githubusercontent.com:sub": f"repo:{REPOSITORY}:environment:{ENVIRONMENT}",
                }},
            }],
        }}}
        self.permission = {"PolicyDocument": {"Version": "2012-10-17", "Statement": [{
            "Effect": "Allow", "Action": "lambda:InvokeFunction",
            "Resource": f"arn:aws:lambda:{REGION}:{ACCOUNT}:function:trove-{ENVIRONMENT}-deploy",
        }]}}
        self.environment = {"name": ENVIRONMENT,
                            "protection_rules": [{"type": "required_reviewers", "reviewers": [
                                {"type": "User", "reviewer": {"id": 123}}]}],
                            "deployment_branch_policy": {"custom_branch_policies": True}}
        self.environment_exists = True
        self.fail_ref_number = None
        self.branch_policies = {"total_count": 1, "branch_policies": [{"name": "main"}]}
        self.protected_branches = []
        self.secrets = set()
        self.variables = {"AWS_REGION": REGION}
        self.writes = []

    def call(self, args, *, stdin=None, read=True):
        if args[0] == "aws":
            if "get-caller-identity" in args:
                return self.identity
            if "get-role" in args:
                return self.role
            if "list-role-policies" in args:
                return {"PolicyNames": ["invoke-deploy"]}
            if "list-attached-role-policies" in args:
                return {"AttachedPolicies": []}
            if "get-role-policy" in args:
                return self.permission
        if args[:2] == ["gh", "api"]:
            if "github.com" not in args:
                raise AssertionError(args)
            if "PUT" in args or "POST" in args:
                import json
                path = args[args.index("--method") + 2]
                payload = json.loads(stdin)
                assert not read
                if "PUT" in args:
                    assert not self.environment_exists and path == f"repos/{REPOSITORY}/environments/{ENVIRONMENT}"
                    self.environment_exists = True
                    self.writes.append(("environment", path, payload))
                    self.environment["protection_rules"][0]["reviewers"] = [
                        {"type": item["type"], "reviewer": {"id": item["id"]}} for item in payload["reviewers"]]
                else:
                    assert path.endswith("/deployment-branch-policies")
                    if self.fail_ref_number == len([action for action, _, _ in self.writes if action == "ref"]) + 1:
                        raise configuration.Refused("Fixture ref creation failed")
                    self.writes.append(("ref", path, payload))
                    self.branch_policies["branch_policies"].append(payload)
                    self.branch_policies["total_count"] += 1
                return None
            path = args[-1]
            if path == "users/reviewer-fixture":
                return {"login": "reviewer-fixture", "id": 123}
            if path == f"repos/{REPOSITORY}/environments?per_page=100":
                return {"total_count": int(self.environment_exists),
                        "environments": [self.environment] if self.environment_exists else []}
            if path == f"repos/{REPOSITORY}/environments/{ENVIRONMENT}":
                return self.environment
            if path == f"repos/{REPOSITORY}/environments/{ENVIRONMENT}/deployment-branch-policies?per_page=100":
                return self.branch_policies
            if path == f"repos/{REPOSITORY}/branches?protected=true&per_page=1":
                return self.protected_branches
        target = ["--repo", f"github.com/{REPOSITORY}", "--env", ENVIRONMENT]
        if args[:3] == ["gh", "secret", "list"] and args[3:] == [*target, "--json", "name"]:
            return [{"name": name} for name in self.secrets]
        if args[:3] == ["gh", "variable", "list"] and args[3:] == [*target, "--json", "name,value"]:
            return [{"name": name, "value": value} for name, value in self.variables.items()]
        if args[0] == "gh" and args[2] == "set" and args[4:] == target:
            assert not read and stdin is not None
            self.writes.append((args[1], args[3], stdin))
            if args[1] == "secret":
                self.secrets.add(args[3])
            else:
                self.variables[args[3]] = stdin
            return None
        raise AssertionError(args)


class ConfigureGithubTests(unittest.TestCase):
    def run_fixture(self, fixture, *, apply, **options):
        with patch.dict(os.environ, WRAPPER, clear=True), patch.object(configuration, "command", fixture.call):
            with contextlib.redirect_stdout(io.StringIO()) as output:
                valid = configuration.configure(ENVIRONMENT, ACCOUNT, REGION, REPOSITORY, HOSTNAME, apply=apply, **options)
        self.assertNotIn(ROLE, output.getvalue())
        return valid, output.getvalue()

    def test_preflight_reports_missing_inputs_without_writes(self):
        fixture = Fixture()
        valid, output = self.run_fixture(fixture, apply=False)
        self.assertFalse(valid)
        self.assertIn("AWS_DEPLOY_ROLE_ARN: missing", output)
        self.assertIn("TROVE_HOSTNAME", output)
        self.assertEqual(fixture.writes, [])

    def test_explicit_apply_sets_role_and_only_changed_variables(self):
        fixture = Fixture()
        valid, output = self.run_fixture(fixture, apply=True)
        self.assertTrue(valid)
        self.assertIn("verify OIDC", output)
        self.assertEqual(fixture.writes, [("secret", "AWS_DEPLOY_ROLE_ARN", ROLE),
                                         ("variable", "TROVE_HOSTNAME", HOSTNAME)])
        valid, output = self.run_fixture(fixture, apply=False)
        self.assertTrue(valid)
        self.assertIn("value cannot be read", output)
        self.run_fixture(fixture, apply=True)
        self.assertEqual(fixture.writes[-1], ("secret", "AWS_DEPLOY_ROLE_ARN", ROLE))
        self.assertEqual(len(fixture.writes), 3)

    def test_wrong_role_trust_or_unprotected_environment_refuses_before_writes(self):
        for condition in ("account", "trust", "permission", "reviewer", "branch", "empty", "catchall", "wildcards", "unprotected"):
            with self.subTest(condition=condition):
                fixture = Fixture()
                if condition == "account":
                    fixture.identity["Account"] = "999988887777"
                elif condition == "trust":
                    fixture.role["Role"]["AssumeRolePolicyDocument"]["Statement"][0]["Condition"] = {}
                elif condition == "permission":
                    fixture.permission["PolicyDocument"]["Statement"][0]["Resource"] = "*"
                elif condition == "reviewer":
                    fixture.environment["protection_rules"] = []
                elif condition == "empty":
                    fixture.branch_policies = {"total_count": 0, "branch_policies": []}
                elif condition == "catchall":
                    fixture.branch_policies["branch_policies"][0]["name"] = "*"
                elif condition == "wildcards":
                    fixture.branch_policies["branch_policies"][0]["name"] = "***"
                elif condition == "unprotected":
                    fixture.environment["deployment_branch_policy"] = {"protected_branches": True}
                else:
                    fixture.environment["deployment_branch_policy"] = None
                with self.assertRaises(configuration.Refused):
                    self.run_fixture(fixture, apply=True)
                self.assertEqual(fixture.writes, [])

    def test_abbreviated_apply_is_not_permission_to_write(self):
        with patch.object(configuration, "command") as command, contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                configuration.main(["--environment", ENVIRONMENT, "--account", ACCOUNT, "--region", REGION,
                                    "--repository", REPOSITORY, "--hostname", HOSTNAME, "--app"])
            command.assert_not_called()

    def test_new_environment_plan_then_protected_creation(self):
        fixture = Fixture()
        fixture.environment_exists = False
        fixture.branch_policies = {"total_count": 0, "branch_policies": []}
        options = {"create": True, "reviewers": ["reviewer-fixture"], "refs": [["branch", "main"], ["tag", "v*beta*"]]}
        valid, output = self.run_fixture(fixture, apply=False, **options)
        self.assertFalse(valid)
        self.assertIn("set AWS_DEPLOY_ROLE_ARN", output)
        self.assertIn("TROVE_HOSTNAME=" + HOSTNAME, output)
        self.assertEqual(fixture.writes, [])
        self.assertTrue(self.run_fixture(fixture, apply=True, **options)[0])
        self.assertEqual([action for action, _, _ in fixture.writes], ["environment", "ref", "ref", "secret", "variable"])
        self.assertTrue(self.run_fixture(fixture, apply=True, **options)[0])
        self.assertEqual([action for action, _, _ in fixture.writes].count("environment"), 1)
        self.assertEqual([action for action, _, _ in fixture.writes].count("ref"), 2)

    def test_partial_creation_resumes_without_replacing_protection(self):
        fixture = Fixture()
        fixture.environment_exists = False
        fixture.branch_policies = {"total_count": 0, "branch_policies": []}
        fixture.fail_ref_number = 2
        options = {"create": True, "reviewers": ["reviewer-fixture"], "refs": [["branch", "main"], ["tag", "v*beta*"]]}
        with self.assertRaises(configuration.Refused):
            self.run_fixture(fixture, apply=True, **options)
        self.assertEqual([action for action, _, _ in fixture.writes], ["environment", "ref"])
        fixture.fail_ref_number = None
        self.assertTrue(self.run_fixture(fixture, apply=True, **options)[0])
        self.assertEqual([action for action, _, _ in fixture.writes], ["environment", "ref", "ref", "secret", "variable"])

    def test_existing_different_protection_never_replaced(self):
        options = {"create": True, "reviewers": ["reviewer-fixture"], "refs": [["branch", "main"]]}
        for difference in ("case", "reviewer", "ref"):
            fixture = Fixture()
            if difference == "case":
                fixture.environment["name"] = ENVIRONMENT.title()
            elif difference == "reviewer":
                fixture.environment["protection_rules"][0]["reviewers"][0]["reviewer"]["id"] = 321
            else:
                fixture.branch_policies = {"total_count": 1, "branch_policies": [{"name": "other"}]}
            with self.subTest(difference=difference), self.assertRaises(configuration.Refused):
                self.run_fixture(fixture, apply=True, **options)
            self.assertEqual(fixture.writes, [])

    def test_wrapper_required_before_any_command(self):
        with patch.dict(os.environ, {}, clear=True), patch.object(configuration, "command") as command:
            with self.assertRaises(configuration.Refused):
                configuration.configure(ENVIRONMENT, ACCOUNT, REGION, REPOSITORY, HOSTNAME, apply=True)
            command.assert_not_called()


if __name__ == "__main__":
    unittest.main()
