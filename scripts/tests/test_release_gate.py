#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Exercise the release gate and the boundaries of the iOS distribution workflow."""

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/check-release-gate.py"
SPEC = importlib.util.spec_from_file_location("release_gate", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
GATE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(GATE)
COMMIT = "a" * 40


def run(name: str, identifier: int = 1, conclusion: str | None = "success", app: str = "github-actions", commit: str = COMMIT) -> dict:
    return {"id": identifier, "name": name, "conclusion": conclusion, "app": {"slug": app}, "head_sha": commit}


def page(total: int, *runs: dict) -> dict:
    return {"total_count": total, "check_runs": list(runs)}


class ReleaseGateTests(unittest.TestCase):
    environment = {
        "name": "testflight",
        "can_admins_bypass": False,
        "protection_rules": [{"type": "required_reviewers", "reviewers": [{"type": "User"}]}],
        "deployment_branch_policy": {"protected_branches": False, "custom_branch_policies": True},
    }
    main = {"type": "branch", "name": "main"}
    policies = {"total_count": 1, "branch_policies": [main]}

    def test_required_checks_come_from_the_branch_rules(self) -> None:
        rules = [{"type": "deletion"}, {"type": "required_status_checks", "parameters": {"required_status_checks": [{"context": "A"}]}}]
        self.assertEqual(GATE.required_checks(rules), {"A"})
        for invalid in ([], [{"type": "deletion"}], {"message": "Not Found"}):
            with self.assertRaises(ValueError):
                GATE.required_checks(invalid)

    def test_every_required_check_must_succeed_on_the_commit(self) -> None:
        GATE.verify_checks({"A", "B"}, [page(3, run("A")), page(3, run("B"), run("C", conclusion="failure"))], COMMIT)
        GATE.verify_checks({"A"}, [page(2, run("A", 2), run("A", 1, "failure"))], COMMIT)
        for runs in ([], [run("A", conclusion="failure")], [run("A", conclusion=None)], [run("A", conclusion="skipped")],
                     [run("A", 1), run("A", 2, "cancelled")], [run("A", app="other")], [run("A", commit="b" * 40)]):
            with self.subTest(runs=runs), self.assertRaises(ValueError):
                GATE.verify_checks({"A"}, [page(len(runs), *runs)], COMMIT)

    def test_only_an_unfinished_check_can_still_pass(self) -> None:
        for runs, pending in (([], True), ([run("B")], True), ([run("A", conclusion=None), run("B")], True),
                              ([run("A", conclusion="failure"), run("B", conclusion=None)], False), ([run("A", conclusion="cancelled")], False)):
            with self.subTest(runs=runs), self.assertRaises(ValueError) as failure:
                GATE.verify_checks({"A", "B"}, [page(len(runs), *runs)], COMMIT)
            self.assertEqual(isinstance(failure.exception, GATE.PendingChecks), pending)

    def test_an_incomplete_list_of_checks_is_refused(self) -> None:
        for pages in ([], [page(2, run("A"))], [page(2, run("A")), page(3, run("B"))]):
            with self.subTest(pages=pages), self.assertRaisesRegex(ValueError, "incomplete"):
                GATE.verify_checks({"A"}, pages, COMMIT)

    def test_environment_needs_reviewers_without_a_bypass(self) -> None:
        GATE.verify_environment(self.environment, self.policies, "testflight")
        without_bypass_setting = {key: value for key, value in self.environment.items() if key != "can_admins_bypass"}
        with self.assertRaises(ValueError):
            GATE.verify_environment(without_bypass_setting, self.policies, "testflight")
        for change in ({"name": "other"}, {"protection_rules": []}, {"deployment_branch_policy": None}, {"can_admins_bypass": True},
                       {"deployment_branch_policy": {"protected_branches": True, "custom_branch_policies": False}},
                       {"protection_rules": [{"type": "required_reviewers", "reviewers": []}]}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                GATE.verify_environment({**self.environment, **change}, self.policies, "testflight")

    def test_environment_accepts_only_the_main_branch(self) -> None:
        stack = {"type": "branch", "name": "deployment/*"}
        for total, branches in ((2, [self.main, stack]), (1, [stack]), (1, [{"type": "tag", "name": "main"}]),
                                (2, [self.main, {"type": "tag", "name": "v*"}]), (31, [self.main]), (0, []), (1, [])):
            with self.subTest(total=total, branches=branches), self.assertRaises(ValueError):
                GATE.verify_environment(self.environment, {"total_count": total, "branch_policies": branches}, "testflight")

    def test_command_waits_for_checks_only_behind_a_protected_environment(self) -> None:
        rules = [{"type": "required_status_checks", "parameters": {"required_status_checks": [{"context": "A"}]}}]
        unprotected = {**self.environment, "protection_rules": []}
        for environment, conclusion, expected in ((self.environment, "success", 0), (self.environment, None, 3),
                                                  (self.environment, "failure", 1), (unprotected, None, 1)):
            with self.subTest(conclusion=conclusion, expected=expected), tempfile.TemporaryDirectory() as directory:
                arguments = ["--commit", COMMIT, "--environment-name", "testflight"]
                for name, value in (("rules", rules), ("checks", [page(1, run("A", conclusion=conclusion))]),
                                    ("environment", environment), ("branch-policies", self.policies)):
                    path = Path(directory) / name
                    path.write_text(json.dumps(value))
                    arguments += [f"--{name}", str(path)]
                result = subprocess.run([sys.executable, str(SCRIPT), *arguments], capture_output=True, text=True)
                self.assertEqual(result.returncode, expected, result.stderr)

    def test_command_fails_closed_on_an_api_error(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "error.json"
            path.write_text(json.dumps({"message": "Not Found"}))
            result = subprocess.run([sys.executable, str(SCRIPT), "--commit", COMMIT, "--rules", str(path), "--checks", str(path),
                                     "--environment-name", "testflight", "--environment", str(path), "--branch-policies", str(path)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("Release gate failed", result.stderr)


class DistributionWorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.workflow = yaml.safe_load((ROOT / ".github/workflows/ios-distribution.yml").read_text())
        self.jobs = self.workflow["jobs"]

    def test_only_main_and_a_manual_start_reach_the_workflow(self) -> None:
        # PyYAML's YAML 1.1 loader reads the unquoted workflow key `on` as True.
        triggers = self.workflow[True]
        self.assertEqual(set(triggers), {"push", "workflow_dispatch"})
        self.assertEqual(triggers["push"]["branches"], ["main"])
        self.assertEqual(self.workflow["permissions"], {"contents": "read"})

    def plan(self, enabled: str, operation: str) -> tuple[str, str]:
        with tempfile.TemporaryDirectory() as directory:
            output, summary = Path(directory) / "output", Path(directory) / "summary"
            summary.touch()
            subprocess.run(["bash", "-e", "-c", self.jobs["plan"]["steps"][0]["run"]], check=True, env={
                "PATH": os.environ["PATH"], "ENABLED": enabled, "OPERATION": operation,
                "GITHUB_OUTPUT": str(output), "GITHUB_STEP_SUMMARY": str(summary)})
            return output.read_text().strip(), summary.read_text()

    def test_only_the_exact_switch_enables_a_release(self) -> None:
        for enabled in ("", "false", "True", "TRUE", "true ", "1", "yes"):
            output, summary = self.plan(enabled, "testflight")
            self.assertEqual(output, "release=none", enabled)
            self.assertIn("TESTFLIGHT_ENABLED is not set to true", summary)
        self.assertEqual(self.plan("true", "testflight"), ("release=testflight", ""))
        self.assertEqual(self.plan("true", "dry-run")[0], "release=none")
        self.assertEqual(self.jobs["plan"]["steps"][0]["env"]["ENABLED"], "${{ vars.TESTFLIGHT_ENABLED }}")

    def test_the_dry_run_uses_no_secret_and_no_environment(self) -> None:
        job = self.jobs["dry-run"]
        self.assertNotIn("needs", job)
        self.assertNotIn("secrets", job)
        self.assertNotIn("environment", job["with"])
        self.assertNotIn("setupsigning", job["with"])

    def test_every_job_with_secrets_waits_for_the_gate_and_an_environment(self) -> None:
        with_secrets = {name for name, job in self.jobs.items() if "secrets." in json.dumps(job)}
        self.assertEqual(with_secrets, {"rehearsal", "testflight", "listing"})
        for name in with_secrets:
            job = self.jobs[name]
            self.assertEqual(job["needs"], ["plan", "gate"])
            self.assertTrue(job["if"].startswith("needs.gate.outputs.ready == 'true' && "))
            self.assertEqual(job["with"]["environment"], "app-store-listing" if name == "listing" else "testflight")
            # Self-hosted runners also run pull request jobs.
            self.assertEqual(job["with"]["runs_on_labels"], '["xcode-27"]')
            self.assertRegex(job["uses"], r"^SchmiedmayerLab/\.github/\.github/workflows/xcode-deploy\.yml@[0-9a-f]{40}$")
            self.assertNotEqual(job["secrets"], "inherit")
            self.assertTrue(job["with"]["command"].startswith('test "$RUNNER_ENVIRONMENT" = github-hosted && '))
        with_environment = {name for name, job in self.jobs.items() if "environment" in job or "environment" in job.get("with", {})}
        self.assertEqual(with_environment, with_secrets)
        self.assertEqual(self.jobs["gate"]["needs"], "plan")
        self.assertEqual(self.jobs["gate"]["if"], "needs.plan.outputs.release != 'none'")
        self.assertIn("refs/heads/main", json.dumps(self.jobs["gate"]))

    def test_a_rehearsal_cannot_reach_app_store_connect(self) -> None:
        self.assertNotIn("APP_STORE_CONNECT", json.dumps(self.jobs["rehearsal"]["secrets"]))
        self.assertIn(' && test -z "$APP_STORE_CONNECT_API_KEY_BASE64$APP_STORE_CONNECT_API_KEY_ID$APP_STORE_CONNECT_ISSUER_ID" && fastlane ',
                      self.jobs["rehearsal"]["with"]["command"])
        self.assertNotIn("BUILD_CERTIFICATE", json.dumps(self.jobs["listing"]))


if __name__ == "__main__":
    unittest.main()
