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
import re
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
        operations = self.workflow[True]["workflow_dispatch"]["inputs"]["operation"]["options"]
        self.assertEqual(operations, ["dry-run", "rehearsal", "testflight", "upload-metadata", "upload-screenshots"])
        for operation in operations:
            for enabled in ("", "false", "True", "TRUE", "true ", "1", "yes"):
                with self.subTest(operation=operation, enabled=enabled):
                    output, summary = self.plan(enabled, operation)
                    self.assertEqual(output, "release=none")
                    if operation != "dry-run":
                        self.assertIn("TESTFLIGHT_ENABLED is not set to true", summary)
            expected = "none" if operation == "dry-run" else operation
            self.assertEqual(self.plan("true", operation)[0], f"release={expected}")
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
        self.assertEqual(job["uses"], "SchmiedmayerLab/.github/.github/workflows/xcodebuild-or-fastlane.yml@"
                                      "7e1b85d9085e05dd86e879660720383c041f9423")
        self.assertEqual({key: value for key, value in job["with"].items() if key != "job_name"}, {
            "path": "TroveiOS", "runsonlabels": '["xcode-27"]', "xcodeversion": "27.2",
            "fastlanelane": "dry_run build_number:${{ github.run_number }}"})

    def test_the_dry_run_lane_archives_without_signing_or_credentials(self) -> None:
        fastfile = (ROOT / "TroveiOS/fastlane/Fastfile").read_text()
        lane = re.search(r"^  lane :dry_run do \|options\|\n(.*?)^  end\n", fastfile, re.MULTILINE | re.DOTALL)
        assert lane is not None
        build = re.search(r"^    build_app\(\n(.*?)^    \)\n", lane.group(1), re.MULTILINE | re.DOTALL)
        assert build is not None
        options = dict(re.findall(r"^      (\w+): (.+?),?$", build.group(1), re.MULTILINE))
        self.assertEqual({key: options.get(key) for key in ("configuration", "destination", "skip_codesigning", "skip_package_ipa")},
                         {"configuration": '"Release"', "destination": '"generic/platform=iOS"', "skip_codesigning": "true",
                          "skip_package_ipa": "true"})
        self.assertNotIn("export_options", options)
        # Every name in the lane, called with or without parentheses, is on this list, so it cannot sign, export or sign in to Apple.
        # String literals count only with their interpolations, and hash keys and method calls on a receiver are left out.
        code = re.sub(r"^\s*#.*$", "", lane.group(1), flags=re.MULTILINE)
        code = re.sub(r"/\\A.*?\\z/", "", code)
        code = re.sub(r'"((?:[^"\\]|\\.)*)"', lambda literal: " ".join(re.findall(r"#\{([^}]*)\}", literal.group(1))), code)
        names = set(re.findall(r"(?<![.:\w\\])([A-Za-z_]\w*[?!]?)(?![\w?!])(?!:[^:])", code))
        self.assertEqual(names, {
            "required_option", "sh", "build_app", "inspect_app", "record", "require_values",
            "options", "build_number", "hostname", "archive_path", "facts", "true", "false", "File", "PROJECT", "BUILD_DIRECTORY", "__dir__"})
        self.assertEqual(re.findall(r"(?<![.\w])sh\(((?:[^()]|\([^()]*\))*)\)", lane.group(1)), [
            '"bash", File.expand_path("../../scripts/check-xcode.sh", __dir__)',
            '"git", "rev-parse", "HEAD", log: false'])
        self.assertNotRegex(lane.group(1), r"CODE_SIGN|APP_STORE_CONNECT|PROVISION")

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

    def run_gate(self, later: dict[str, object]) -> tuple[int, str, str]:
        """Runs the polling step: the checks pass after one wait, and `later` replaces protection inputs at that moment."""
        rules = [{"type": "required_status_checks", "parameters": {"required_status_checks": [{"context": "A"}]}}]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            current = {"rules": rules, "policies": ReleaseGateTests.policies, "environment": ReleaseGateTests.environment,
                       "checks": [page(1, run("A", conclusion=None))]}
            changed = {**current, **later, "checks": [page(1, run("A"))]}
            for name, value in current.items():
                (root / name).write_text(json.dumps(value))
                (root / f"later-{name}").write_text(json.dumps(changed[name]))
            # Each request must name the commit, the branch and the environment of the run. Anything else fails.
            for name, script in (("gh", f"""case "$*" in
                "api --paginate --slurp repos/owner/repository/commits/{COMMIT}/check-runs?per_page=100") cat "$ROOT/checks" ;;
                "api repos/owner/repository/rules/branches/main") cat "$ROOT/rules" ;;
                "api repos/owner/repository/environments/testflight") cat "$ROOT/environment" ;;
                "api repos/owner/repository/environments/testflight/deployment-branch-policies?per_page=100") cat "$ROOT/policies" ;;
                *) echo "unexpected request: $*" >&2; exit 1 ;; esac"""),
                                 ("sleep", 'for name in checks rules policies environment; do mv "$ROOT/later-$name" "$ROOT/$name"; done')):
                (root / name).write_text(f"#!/bin/bash\nset -e\n{script}\n")
                (root / name).chmod(0o755)
            (root / "output").touch()
            result = subprocess.run(["bash", "-e", "-c", self.gate_step()["run"]], cwd=ROOT, capture_output=True, text=True, timeout=60, env={
                "PATH": f"{directory}:{Path(sys.executable).parent}:{os.environ['PATH']}", "ROOT": directory, "RUNNER_TEMP": directory,
                "GITHUB_REPOSITORY": "owner/repository", "GITHUB_SHA": COMMIT, "GITHUB_EVENT_NAME": "workflow_dispatch",
                "ENVIRONMENT": "testflight", "GITHUB_OUTPUT": str(root / "output"), "GITHUB_STEP_SUMMARY": str(root / "summary")})
            self.assertFalse((root / "later-checks").exists(), result.stderr)
            return result.returncode, (root / "output").read_text(), result.stderr

    def test_the_gate_reads_the_protection_again_when_the_checks_have_passed(self) -> None:
        self.assertEqual(self.run_gate({})[:2], (0, "ready=true\n"))
        # Each protection input changes on its own while the checks run.
        for later in ({"environment": {**ReleaseGateTests.environment, "protection_rules": []}},
                      {"rules": [{"type": "deletion"}]},
                      {"policies": {"total_count": 1, "branch_policies": [{"type": "branch", "name": "*"}]}}):
            with self.subTest(later=later):
                status, output, error = self.run_gate(later)
                self.assertEqual((status, output), (1, ""), error)
                self.assertNotIn("unexpected request", error)

    def test_the_hostname_is_a_dns_name_in_the_workflow_and_the_archive_lane(self) -> None:
        step = next(step for step in self.jobs["gate"]["steps"] if step.get("id") == "configuration")
        fastfile = (ROOT / "TroveiOS/fastlane/Fastfile").read_text()
        archive = re.search(r"^  lane :archive do \|options\|\n(.*?)^  end\n", fastfile, re.MULTILINE | re.DOTALL)
        assert archive is not None
        self.assertIn("    hostname = required_option(options, :hostname, HOSTNAME_FORMAT)\n", archive.group(1))
        label = "a" * 63
        cases = (("study.example.org", True), ("a1.b-2.org", True), (".".join([label] * 3) + ".org", True),
                 ("-study.example.org", False), ("study-.example.org", False), ("study.-example.org", False),
                 ("a" * 64 + ".org", False), (".".join([label] * 4) + ".org", False), ("localhost", False),
                 ("Study.example.org", False), ("study..org", False), ("study.example.org.", False),
                 ("127.0.0.1", False), ("10.0.0.8", False), ("study.example.123", False), ("127.0.0.0x1", False),
                 ("study.a1", False), ("study.app", True))
        # Runs the Fastfile's own constant and validator, with fastlane's error reporting replaced by an exception.
        validator = """
            source = File.read(ARGV.fetch(0))
            eval(source[/^HOSTNAME_FORMAT = .*$/] + "\\n" + source[/^def required_option\\(.*?^end$/m])
            module UI; def self.user_error!(message) = raise(ArgumentError, message); end
            $stdin.each_line(chomp: true) do |value|
              puts(begin; required_option({ hostname: value }, :hostname, HOSTNAME_FORMAT) == value; rescue ArgumentError; false; end)
            end
        """
        accepted = subprocess.run(["ruby", "-e", validator, str(ROOT / "TroveiOS/fastlane/Fastfile")], capture_output=True, text=True,
                                  input="".join(f"{hostname}\n" for hostname, _ in cases), check=True).stdout.split()
        self.assertEqual(accepted, ["true" if valid else "false" for _, valid in cases])
        for hostname, valid in cases:
            with self.subTest(hostname=hostname), tempfile.TemporaryDirectory() as directory:
                result = subprocess.run(["bash", "-e", "-c", step["run"]], cwd=ROOT, capture_output=True, text=True, env={
                    "PATH": os.environ["PATH"], "HOSTNAME_VALUE": hostname, "GROUP_VALUE": "Internal", "OPERATION": "testflight",
                    "GITHUB_SHA": COMMIT, "GITHUB_RUN_NUMBER": "1", "GITHUB_OUTPUT": f"{directory}/output",
                    "GITHUB_STEP_SUMMARY": f"{directory}/summary"})
                self.assertEqual(result.returncode == 0, valid, result.stdout + result.stderr)

    def test_each_release_job_has_its_operation_lane_environment_and_secrets(self) -> None:
        signing = {"BUILD_CERTIFICATE_BASE64", "BUILD_PROVISION_PROFILE_BASE64", "P12_PASSWORD"}
        upload = {"APP_STORE_CONNECT_API_KEY_BASE64", "APP_STORE_CONNECT_API_KEY_ID", "APP_STORE_CONNECT_ISSUER_ID"}
        build = 'build_number:"${{ github.run_number }}" hostname:"${{ needs.gate.outputs.hostname }}"'
        expected = {
            "rehearsal": ("needs.plan.outputs.release == 'rehearsal'", "testflight", signing, f"archive {build}"),
            "testflight": ("needs.plan.outputs.release == 'testflight'", "testflight", signing | upload,
                           f'deploy {build} group:"${{{{ needs.gate.outputs.group }}}}"'),
            "listing": ("(needs.plan.outputs.release == 'upload-metadata' || needs.plan.outputs.release == 'upload-screenshots')",
                        "app-store-listing", upload,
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
                self.assertEqual(job["if"], f"github.run_attempt == 1 && needs.gate.outputs.ready == 'true' && {condition}")
                self.assertRegex(job["uses"], r"^SchmiedmayerLab/\.github/\.github/workflows/xcode-deploy\.yml@[0-9a-f]{40}$")
                self.assertEqual(job["secrets"], {secret: f"${{{{ secrets.{secret} }}}}" for secret in secrets})
                self.assertEqual(job["with"]["environment"], environment)
                self.assertEqual(job["with"].get("setup_signing", False), name != "listing")
                self.assertEqual(job["with"]["runs_on_labels"], '["xcode-27"]')
                self.assertEqual(job["with"]["command"], f'test "$RUNNER_ENVIRONMENT" = github-hosted && fastlane {lane}')


if __name__ == "__main__":
    unittest.main()
