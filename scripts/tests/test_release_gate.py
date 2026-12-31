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
        "protection_rules": [{"type": "required_reviewers", "reviewers": [{"type": "User", "reviewer": {"id": 1}}]}],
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
                       {"protection_rules": [{"type": "required_reviewers", "reviewers": []}]},
                       {"protection_rules": [{"type": "required_reviewers", "reviewers": [{}]}]},
                       {"protection_rules": [{"type": "required_reviewers", "reviewers": [{"type": "User", "reviewer": {"id": None}}]}]},
                       {"protection_rules": [{"type": "required_reviewers", "reviewers": [{"type": "User", "reviewer": {"id": True}}]}]}):
            with self.subTest(change=change), self.assertRaises((ValueError, KeyError)):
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
        plan = self.jobs["plan"]
        self.assertEqual(plan["outputs"], {"release": "${{ steps.plan.outputs.release }}"})
        self.assertEqual([step.get("id") for step in plan["steps"]], ["plan"])
        self.assertEqual(plan["steps"][0]["env"], {
            "ENABLED": "${{ vars.TESTFLIGHT_ENABLED }}",
            "OPERATION": "${{ github.event_name == 'push' && 'testflight' || inputs.operation }}"})

    def test_the_dry_run_only_archives_without_signing(self) -> None:
        job = self.jobs["dry-run"]
        self.assertEqual(set(job), {"name", "if", "concurrency", "uses", "permissions", "with"})
        self.assertEqual(job["if"], "github.event_name == 'push' || inputs.operation == 'dry-run'")
        self.assertEqual({key: value for key, value in job["with"].items() if key != "job_name"}, {
            "path": "TroveiOS", "runsonlabels": '["xcode-27"]', "xcodeversion": "27.2",
            "fastlanelane": "dry_run build_number:${{ github.run_number }}"})

    def gate_step(self) -> dict:
        return next(step for step in self.jobs["gate"]["steps"] if step.get("id") == "checks")

    def test_the_gate_accepts_only_main_and_passes_on_its_own_result(self) -> None:
        gate = self.jobs["gate"]
        self.assertEqual((gate["needs"], gate["if"]), ("plan", "needs.plan.outputs.release != 'none'"))
        self.assertEqual(gate["outputs"]["ready"], "${{ steps.checks.outputs.ready }}")
        guard = gate["steps"][0]
        self.assertEqual(guard["if"], "github.ref != 'refs/heads/main'")
        self.assertEqual(subprocess.run(["bash", "-e", "-c", guard["run"]], capture_output=True).returncode, 1)
        self.assertEqual(self.gate_step()["env"]["ENVIRONMENT"],
                         "${{ startsWith(needs.plan.outputs.release, 'upload-') && 'app-store-listing' || 'testflight' }}")
        # A step that continues after a failure would let the job succeed.
        self.assertNotIn("continue-on-error", json.dumps(gate))

    def test_the_gate_reads_the_protection_again_when_the_checks_have_passed(self) -> None:
        rules = [{"type": "required_status_checks", "parameters": {"required_status_checks": [{"context": "A"}]}}]
        unprotected = {**ReleaseGateTests.environment, "protection_rules": []}
        for later, status, output in ((ReleaseGateTests.environment, 0, "ready=true\n"), (unprotected, 1, "")):
            with self.subTest(output=output), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                for name, value in (("rules", rules), ("policies", ReleaseGateTests.policies),
                                    ("checks", [page(1, run("A", conclusion=None))]), ("environment", ReleaseGateTests.environment),
                                    ("later-checks", [page(1, run("A"))]), ("later-environment", later)):
                    (root / name).write_text(json.dumps(value))
                # The checks pass and the environment changes while the gate waits.
                for name, script in (("gh", """case "$*" in
                    *check-runs*) cat "$ROOT/checks" ;; *branch-policies*) cat "$ROOT/policies" ;;
                    *environments*) cat "$ROOT/environment" ;; *rules*) cat "$ROOT/rules" ;; *) exit 1 ;; esac"""),
                                     ("sleep", 'mv "$ROOT/later-checks" "$ROOT/checks"; mv "$ROOT/later-environment" "$ROOT/environment"')):
                    (root / name).write_text(f"#!/bin/bash\nset -e\n{script}\n")
                    (root / name).chmod(0o755)
                (root / "output").touch()
                result = subprocess.run(["bash", "-e", "-c", self.gate_step()["run"]], cwd=ROOT, capture_output=True, text=True, timeout=60, env={
                    "PATH": f"{directory}:{Path(sys.executable).parent}:{os.environ['PATH']}", "ROOT": directory, "RUNNER_TEMP": directory,
                    "GITHUB_REPOSITORY": "owner/repository", "GITHUB_SHA": COMMIT, "GITHUB_EVENT_NAME": "workflow_dispatch",
                    "ENVIRONMENT": "testflight", "GITHUB_OUTPUT": str(root / "output"), "GITHUB_STEP_SUMMARY": str(root / "summary")})
                self.assertEqual((result.returncode, (root / "output").read_text()), (status, output), result.stderr)
                self.assertFalse((root / "later-checks").exists())

    def test_each_release_job_has_its_operation_lane_environment_and_secrets(self) -> None:
        signing = {"BUILD_CERTIFICATE_BASE64", "BUILD_PROVISION_PROFILE_BASE64", "P12_PASSWORD"}
        upload = {"APP_STORE_CONNECT_API_KEY_BASE64", "APP_STORE_CONNECT_API_KEY_ID", "APP_STORE_CONNECT_ISSUER_ID"}
        build = 'build_number:"${{ github.run_number }}" hostname:"${{ needs.gate.outputs.hostname }}"'
        expected = {
            "rehearsal": ("needs.plan.outputs.release == 'rehearsal'", "testflight", signing, f"archive {build}"),
            "testflight": ("needs.plan.outputs.release == 'testflight'", "testflight", signing | upload,
                           f'deploy {build} group:"${{{{ needs.gate.outputs.group }}}}"'),
            "listing": ("startsWith(needs.plan.outputs.release, 'upload-')", "app-store-listing", upload,
                        "${{ needs.plan.outputs.release == 'upload-metadata' && 'upload_metadata' || 'upload_store_screenshots' }}"),
        }
        # Any other job must not name a secret, inherit the secrets or select an environment.
        self.assertEqual(set(self.jobs), {"plan", "dry-run", "gate", *expected})
        for name in ("plan", "dry-run", "gate"):
            self.assertNotRegex(json.dumps(self.jobs[name]), r"\bsecrets\b")
            self.assertNotIn("environment", {*self.jobs[name], *self.jobs[name].get("with", {})})
        for name, (condition, environment, secrets, lane) in expected.items():
            with self.subTest(job=name):
                job = self.jobs[name]
                self.assertEqual(job["needs"], ["plan", "gate"])
                self.assertEqual(job["if"], f"needs.gate.outputs.ready == 'true' && {condition}")
                self.assertRegex(job["uses"], r"^SchmiedmayerLab/\.github/\.github/workflows/xcode-deploy\.yml@[0-9a-f]{40}$")
                self.assertEqual(job["secrets"], {secret: f"${{{{ secrets.{secret} }}}}" for secret in secrets})
                self.assertEqual(job["with"]["environment"], environment)
                self.assertEqual(job["with"].get("setup_signing", False), name != "listing")
                self.assertEqual(job["with"]["runs_on_labels"], '["xcode-27"]')
                self.assertEqual(job["with"]["command"], f'test "$RUNNER_ENVIRONMENT" = github-hosted && fastlane {lane}')


if __name__ == "__main__":
    unittest.main()
