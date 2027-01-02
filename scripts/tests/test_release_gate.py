#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Exercise the release gate and the boundaries of the iOS distribution workflow."""

import importlib.util
import itertools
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


def hooks(fastfile: str) -> list[str]:
    """Direct hook identifiers in the code, found with Ruby's own lexer, so comments and strings do not count.

    A direct declaration counts with or without a receiver or parentheses, and so does any other identifier with a hook name. A hook
    reached dynamically, for example through `send` with a string, is not found; the text snapshots of the lane and the shared hook
    are the other part of the review.
    """
    lexer = """
        require "ripper"
        names = %w[before_all after_all before_each after_each error]
        Ripper.lex($stdin.read).each { |(_, type, token, _)| puts(token) if type == :on_ident && names.include?(token) }
    """
    return subprocess.run(["ruby", "-e", lexer], input=fastfile, capture_output=True, text=True, check=True).stdout.split()


def strings(value: object) -> list[str]:
    """Every string in parsed YAML, keys included, so a reference cannot hide in an escape, a line break or a nested value."""
    if isinstance(value, dict):
        return [text for key, item in value.items() for text in (*strings(key), *strings(item))]
    if isinstance(value, list):
        return [text for item in value for text in strings(item)]
    return [value] if isinstance(value, str) else []


def names_secrets(value: object) -> bool:
    return any(re.search(r"\bsecrets\b", text, re.IGNORECASE) for text in strings(value))


def status_rule(*checks: dict) -> dict:
    return {"type": "required_status_checks", "parameters": {"required_status_checks": list(checks)}}


def required(*contexts: str) -> list[list[dict]]:
    """The one page of branch rules that requires the named checks in one rule, as the paginated request returns it."""
    return [[{"type": "deletion"}, status_rule(*({"context": context} for context in contexts))]]


IDENTIFIERS = itertools.count(1000)


def run(name: str, identifier: int | None = None, conclusion: str | None = "success", app: str = "github-actions", commit: str = COMMIT) -> dict:
    """A check run, with a new identifier unless the test needs a particular one."""
    identifier = next(IDENTIFIERS) if identifier is None else identifier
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
        self.assertEqual(GATE.required_checks(required("A", "B")), {"A", "B"})
        # Requirements can be spread over several rules and pages, and an integration binding on a later page counts too.
        spread = [[{"type": "deletion"}, status_rule({"context": "A"})], [status_rule({"context": "B"}), status_rule({"context": "C"})]]
        self.assertEqual(GATE.required_checks(spread), {"A", "B", "C"})
        with self.assertRaisesRegex(ValueError, "integration"):
            GATE.required_checks([*required("A"), [status_rule({"context": "B", "integration_id": 15368})]])
        for invalid in ([], [[]], [[{"type": "deletion"}]], [{"type": "deletion"}], {"message": "Not Found"}):
            with self.assertRaises(ValueError):
                GATE.required_checks(invalid)

    def test_every_required_check_must_succeed_on_the_commit(self) -> None:
        GATE.verify_checks({"A", "B"}, [page(3, run("A")), page(3, run("B"), run("C", conclusion="failure"))], COMMIT)
        GATE.verify_checks({"A"}, [page(2, run("A", 2), run("A", 1, "failure"))], COMMIT)
        for runs in ([], [run("A", conclusion="failure")], [run("A", conclusion=None)], [run("A", conclusion="skipped")],
                     [run("A", 1), run("A", 2, "cancelled")], [run("A", app="other")], [run("A", commit="b" * 40)]):
            with self.subTest(runs=runs), self.assertRaises(ValueError):
                GATE.verify_checks({"A"}, [page(len(runs), *runs)], COMMIT)

    def test_every_run_is_checked_for_its_commit_and_app(self) -> None:
        # A is valid. B from another commit fails the gate, and B from another app is no eligible run, beside A or on the next page.
        for invalid, expected in ((run("B", commit="b" * 40), "^Check runs belong to another commit$"),
                                  (run("B", app="other"), "^Required checks that have not finished: B$")):
            for pages in ([page(2, run("A"), invalid)], [page(2, run("A")), page(2, invalid)]):
                with self.subTest(pages=pages), self.assertRaisesRegex(ValueError, expected) as failure:
                    GATE.verify_checks({"A", "B"}, pages, COMMIT)
                self.assertEqual(isinstance(failure.exception, GATE.PendingChecks), invalid["app"]["slug"] == "other")

    def test_every_finished_conclusion_except_success_fails(self) -> None:
        for conclusion in ("failure", "cancelled", "skipped", "neutral", "timed_out", "action_required", "stale", "startup_failure"):
            with self.subTest(conclusion=conclusion), self.assertRaisesRegex(ValueError, "^Required checks without success on this commit: A$") as failure:
                GATE.verify_checks({"A"}, [page(1, run("A", conclusion=conclusion))], COMMIT)
            self.assertNotIsInstance(failure.exception, GATE.PendingChecks)

    def test_a_run_of_another_app_never_decides_a_check(self) -> None:
        # Another app reports a newer run under the same name. Only the GitHub Actions run counts, in either order and over two pages.
        for eligible, foreign, expected in (("failure", "success", "^Required checks without success on this commit: A$"),
                                            (None, "success", "^Required checks that have not finished: A$"), ("success", "failure", None),
                                            ("success", None, None), ("failure", None, "^Required checks without success on this commit: A$")):
            runs = [run("A", 10, eligible), run("A", 20, foreign, app="other")]
            for pages in ([page(2, *runs)], [page(2, *reversed(runs))], [page(2, runs[0]), page(2, runs[1])], [page(2, runs[1]), page(2, runs[0])]):
                with self.subTest(eligible=eligible, foreign=foreign, pages=pages):
                    if expected is None:
                        GATE.verify_checks({"A"}, pages, COMMIT)
                        continue
                    with self.assertRaisesRegex(ValueError, expected) as failure:
                        GATE.verify_checks({"A"}, pages, COMMIT)
                    self.assertEqual(isinstance(failure.exception, GATE.PendingChecks), eligible is None)
        # A run of the same name on another commit fails the gate, also beside a valid run.
        for pages in ([page(2, run("A", 10), run("A", 20, commit="b" * 40))], [page(2, run("A", 20, commit="b" * 40)), page(2, run("A", 10))]):
            with self.subTest(pages=pages), self.assertRaisesRegex(ValueError, "^Check runs belong to another commit$"):
                GATE.verify_checks({"A"}, pages, COMMIT)

    def test_only_an_unfinished_check_can_still_pass(self) -> None:
        for runs, pending in (([], True), ([run("B")], True), ([run("A", conclusion=None), run("B")], True),
                              ([run("A", conclusion="failure"), run("B", conclusion=None)], False), ([run("A", conclusion="cancelled")], False)):
            with self.subTest(runs=runs), self.assertRaises(ValueError) as failure:
                GATE.verify_checks({"A", "B"}, [page(len(runs), *runs)], COMMIT)
            self.assertEqual(isinstance(failure.exception, GATE.PendingChecks), pending)

    def test_a_newer_unfinished_run_replaces_an_older_success(self) -> None:
        older, newer = run("A", 1), run("A", 2, None)
        for runs in ([older, newer], [newer, older]):
            # The pair can share a page or be split over two pages, in either order.
            for pages in ([page(2, *runs)], [page(2, runs[0]), page(2, runs[1])]):
                with self.subTest(order=[entry["id"] for entry in runs], pages=len(pages)), \
                        self.assertRaisesRegex(GATE.PendingChecks, "^Required checks that have not finished: A$"):
                    GATE.verify_checks({"A"}, pages, COMMIT)
        GATE.verify_checks({"A"}, [page(2, older, run("A", 2))], COMMIT)
        with self.assertRaises(ValueError) as failure:
            GATE.verify_checks({"A"}, [page(2, run("A", 2, "failure"), older)], COMMIT)
        self.assertNotIsInstance(failure.exception, GATE.PendingChecks)

    def test_an_incomplete_list_of_checks_is_refused(self) -> None:
        success = run("A", 10)
        # The second page repeats the first run, which hides a second run, so the gate asks again.
        changed = [page(4, run("A", 10), run("B", 20), run("C", 30, None)), page(4, run("C", 30))]
        for pages in ([], [page(2, run("A"))], [page(2, run("A")), page(3, run("B"))], [page(2, success), page(2, success)],
                      [page(2, success, success)], changed, [page(3, run("A")), page(2, run("B"))],
                      [page(2, run("A"), run("B")), page(2, run("C"))],
                      # The totals match the distinct runs, but the second page repeats run 10 with another conclusion.
                      [page(2, run("A", 10)), page(2, run("A", 10, "failure"), run("B", 20))]):
            with self.subTest(pages=pages), self.assertRaisesRegex(GATE.PendingChecks, "^The list of check runs is incomplete$"):
                GATE.verify_checks({"A", "B"}, pages, COMMIT)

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
        # A succeeds in every case, so the result depends on the second required check.
        unprotected = {**self.environment, "protection_rules": []}
        for environment, second, expected in ((self.environment, [run("B", 2)], 0), (self.environment, [], 3),
                                              (self.environment, [run("B", 2, None)], 3), (self.environment, [run("B", 2, "failure")], 1),
                                              (unprotected, [run("B", 2, None)], 1)):
            runs = [run("A"), *second]
            with self.subTest(second=second, expected=expected), tempfile.TemporaryDirectory() as directory:
                arguments = ["--commit", COMMIT, "--environment-name", "testflight"]
                for name, value in (("rules", required("A", "B")), ("checks", [page(len(runs), *runs)]),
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
        self.assertEqual(triggers["push"], {"branches": ["main"], "paths": [
            "TroveiOS/**", "!TroveiOS/**/*.md", "TroveAPI/**", "scripts/check-release-gate.py", "scripts/check-xcode.sh",
            ".github/workflows/ios-distribution.yml"]})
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

    def test_the_dry_run_job_calls_the_pinned_archive_workflow(self) -> None:
        job = self.jobs["dry-run"]
        self.assertEqual(set(job), {"name", "if", "concurrency", "uses", "permissions", "with"})
        self.assertEqual(job["if"], "github.event_name == 'push' || inputs.operation == 'dry-run'")
        # A newer run of the same event on the same branch cancels a running archive.
        self.assertEqual(job["concurrency"], {"group": "ios-distribution-dry-run-${{ github.event_name }}-${{ github.ref }}", "cancel-in-progress": True})
        self.assertEqual(job["uses"], "SchmiedmayerLab/.github/.github/workflows/xcodebuild-or-fastlane.yml@"
                                      "7e1b85d9085e05dd86e879660720383c041f9423")
        self.assertEqual({key: value for key, value in job["with"].items() if key != "job_name"}, {
            "path": "TroveiOS", "runsonlabels": '["xcode-27"]', "xcodeversion": "27.2",
            "fastlanelane": "dry_run build_number:${{ github.run_number }}"})

    def test_the_reviewed_dry_run_lane_and_shared_hook_are_unchanged(self) -> None:
        # The complete lane, so any added call, signing option or credential fails this test until it is reviewed here.
        expected = """  lane :dry_run do |options|
    build_number = required_option(options, :build_number, /\\A[1-9]\\d*\\z/)
    # A reserved name shows that the build setting reaches the app. This build is never distributed.
    hostname = "study.example.org"
    sh("bash", File.expand_path("../../scripts/check-xcode.sh", __dir__))
    archive_path = File.join(BUILD_DIRECTORY, "Unsigned.xcarchive")
    build_app(
      project: PROJECT,
      scheme: "Trove",
      configuration: "Release",
      destination: "generic/platform=iOS",
      archive_path: archive_path,
      derived_data_path: options[:derived_data] || ".derivedData",
      skip_codesigning: true,
      skip_package_ipa: true,
      skip_profile_detection: true,
      disable_package_automatic_updates: true,
      xcargs: "-skipPackagePluginValidation -skipMacroValidation " \\
              "CURRENT_PROJECT_VERSION=#{build_number} TROVE_HOSTNAME=#{hostname}"
    )
    facts = inspect_app(File.join(archive_path, "Products", "Applications", "Trove.app"))
    record("Unsigned Release Archive", { "Commit" => sh("git", "rev-parse", "HEAD", log: false).strip, **facts })
    require_values(facts, build_number, hostname)
  end
"""
        fastfile = (ROOT / "TroveiOS/fastlane/Fastfile").read_text()
        lane = re.search(r"^  lane :dry_run do \|options\|\n.*?^  end\n", fastfile, re.MULTILINE | re.DOTALL)
        assert lane is not None
        self.assertEqual(lane.group(0), expected)
        # Every lane runs the shared hook first, so it is reviewed here too, and no other direct hook identifier may appear.
        hook = re.search(r"^  before_all do\n.*?^  end\n", fastfile, re.MULTILINE | re.DOTALL)
        assert hook is not None
        self.assertEqual(hook.group(0), """  before_all do
    ENV["FASTLANE_XCODEBUILD_SETTINGS_TIMEOUT"] = "120"
    ENV["FASTLANE_XCODEBUILD_SETTINGS_RETRIES"] = "4"
  end
""")
        self.assertEqual(hooks(fastfile), ["before_all"])

    def test_direct_hook_identifiers_are_found(self) -> None:
        for declaration in ("after_all do |lane|\nend", "  self.after_all do |lane|\nend", "before_each { |lane| }", "x = 1; error do |lane, exception|\nend",
                            "  self.before_each{ |lane| }", "after_all() do |lane|\nend", "  self.after_all() do |lane|\nend", "after_each(&block)"):
            with self.subTest(declaration=declaration):
                self.assertEqual(len(hooks(declaration)), 1)
        for other in ('UI.user_error!("Pass a valid name.")', 'result["error"]', "error_count = 0", "# after_all do", 'text = "after_all do"'):
            with self.subTest(other=other):
                self.assertEqual(hooks(other), [])

    def gate_step(self) -> dict:
        return next(step for step in self.jobs["gate"]["steps"] if step.get("id") == "checks")

    def test_the_secret_search_reads_every_parsed_string(self) -> None:
        for job in ("env:\n  TOKEN: |\n    ${{\n    secrets.TOKEN }}\n", "steps:\n  - run: echo ${{ Secrets.Token }}\n",
                    "secrets: inherit\n", "with:\n  values: [a, {b: \"${{ SECRETS['B'] }}\"}]\n", "env:\n  TOKEN: \"${{\\tsecrets.TOKEN }}\"\n"):
            with self.subTest(job=job):
                self.assertTrue(names_secrets(yaml.safe_load(job)))
        self.assertFalse(names_secrets(yaml.safe_load("steps:\n  - run: echo \"${{ github.sha }}\"\n    env: {NAME: undisclosed}\n")))

    def test_the_gate_accepts_only_main_and_passes_on_its_own_result(self) -> None:
        gate = self.jobs["gate"]
        self.assertEqual((gate["needs"], gate["if"]), ("plan", "needs.plan.outputs.release != 'none'"))
        self.assertEqual(gate["outputs"], {"ready": "${{ steps.checks.outputs.ready }}", "hostname": "${{ steps.configuration.outputs.hostname }}",
                                           "group": "${{ steps.configuration.outputs.group }}"})
        # The shell compares the branch, because expressions compare strings without case.
        guard = gate["steps"][0]
        self.assertNotIn("if", guard)
        for ref, expected in (("refs/heads/main", 0), ("refs/heads/Main", 1), ("refs/heads/feature", 1), ("refs/tags/main", 1),
                              ("refs/tags/v1.0.0", 1), ("refs/heads/main2", 1), ("", 1)):
            with self.subTest(ref=ref):
                result = subprocess.run(["bash", "-e", "-c", guard["run"]], capture_output=True, env={"PATH": os.environ["PATH"], "GITHUB_REF": ref})
                self.assertEqual(result.returncode, expected)
        self.assertEqual(self.gate_step()["env"]["ENVIRONMENT"],
                         "${{ startsWith(needs.plan.outputs.release, 'upload-') && 'app-store-listing' || 'testflight' }}")
        # A step that continues after a failure would let the job succeed.
        self.assertNotIn("continue-on-error", json.dumps(gate))

    def run_gate(self, *stages: dict[str, object], event: str = "workflow_dispatch", main: str | None = None,
                 environment: str = "testflight") -> tuple[int, str, str, str]:
        """Runs the polling step. Check A is pending at first; after each wait the next stage replaces inputs, and A has passed.

        `main` is the answer to the request for the newest commit on main, None a failed request. The fake API answers only
        for `environment`, so a request for another environment fails.
        """
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            current = {"rules": required("A"), "policies": ReleaseGateTests.policies,
                       "environment": {**ReleaseGateTests.environment, "name": environment}, "checks": [page(1, run("A", conclusion=None))]}
            for name, value in current.items():
                (root / name).write_text(json.dumps(value))
            for number, stage in enumerate(stages, 1):
                for name, value in {"checks": [page(1, run("A"))], **stage}.items():
                    (root / f"stage{number}-{name}").write_text(json.dumps(value))
            if main is not None:
                (root / "main").write_text(main + "\n")
            # Each request must name the commit, the branch and the environment of the run. Anything else fails.
            for name, script in (("gh", f"""case "$*" in
                "api --paginate --slurp repos/owner/repository/commits/{COMMIT}/check-runs?per_page=100") cat "$ROOT/checks" ;;
                "api --paginate --slurp repos/owner/repository/rules/branches/main?per_page=100") cat "$ROOT/rules" ;;
                "api repos/owner/repository/environments/{environment}") cat "$ROOT/environment" ;;
                "api repos/owner/repository/environments/{environment}/deployment-branch-policies?per_page=100") cat "$ROOT/policies" ;;
                "api repos/owner/repository/commits/main --jq .sha") cat "$ROOT/main" ;;
                *) echo "unexpected request: $*" >&2; exit 1 ;; esac"""),
                                 ("sleep", """waits=$(( $(cat "$ROOT/waits" 2> /dev/null || echo 0) + 1 ))
                echo "$waits" > "$ROOT/waits"
                for file in "$ROOT/stage$waits-"*; do mv "$file" "$ROOT/${file##*/stage$waits-}"; done""")):
                (root / name).write_text(f"#!/bin/bash\nset -e\n{script}\n")
                (root / name).chmod(0o755)
            (root / "output").touch()
            (root / "summary").touch()
            result = subprocess.run(["bash", "-e", "-c", self.gate_step()["run"]], cwd=ROOT, capture_output=True, text=True, timeout=60, env={
                "PATH": f"{directory}:{Path(sys.executable).parent}:{os.environ['PATH']}", "ROOT": directory, "RUNNER_TEMP": directory,
                "GITHUB_REPOSITORY": "owner/repository", "GITHUB_SHA": COMMIT, "GITHUB_EVENT_NAME": event,
                "ENVIRONMENT": environment, "GITHUB_OUTPUT": str(root / "output"), "GITHUB_STEP_SUMMARY": str(root / "summary")})
            waits = int((root / "waits").read_text()) if (root / "waits").exists() else 0
            self.assertEqual(waits, len(stages), result.stderr)
            return result.returncode, (root / "output").read_text(), result.stdout + result.stderr, (root / "summary").read_text()

    def test_the_gate_reads_the_protection_again_when_the_checks_have_passed(self) -> None:
        self.assertEqual(self.run_gate({})[:2], (0, "ready=true\n"))
        # Each protection input changes on its own while the checks run.
        for later in ({"environment": {**ReleaseGateTests.environment, "protection_rules": []}},
                      {"rules": [[{"type": "deletion"}]]},
                      {"policies": {"total_count": 1, "branch_policies": [{"type": "branch", "name": "*"}]}}):
            with self.subTest(later=later):
                status, output, error, _ = self.run_gate(later)
                self.assertEqual((status, output), (1, ""), error)
                self.assertNotIn("unexpected request", error)

    def test_the_gate_checks_the_environment_of_the_operation(self) -> None:
        for environment in ("testflight", "app-store-listing"):
            with self.subTest(environment=environment):
                self.assertEqual(self.run_gate({}, environment=environment)[:2], (0, "ready=true\n"))
                unprotected = {"environment": {**ReleaseGateTests.environment, "name": environment, "protection_rules": []}}
                status, output, error, _ = self.run_gate(unprotected, environment=environment)
                self.assertEqual((status, output), (1, ""), error)
                # The environment's own branch policies decide.
                policies = {"policies": {"total_count": 1, "branch_policies": [{"type": "branch", "name": "*"}]}}
                self.assertEqual(self.run_gate(policies, environment=environment)[:2], (1, ""))

    def test_the_gate_waits_for_a_check_that_becomes_required_during_the_wait(self) -> None:
        both = required("A", "B")
        self.assertEqual(self.run_gate({"rules": both, "checks": [page(2, run("A"), run("B", 2, None))]},
                                       {"checks": [page(2, run("A"), run("B", 2))]})[:2], (0, "ready=true\n"))
        for stages in (({"rules": both, "checks": [page(2, run("A"), run("B", 2, "failure"))]},),
                       ({"rules": both}, {"checks": [page(2, run("A"), run("B", 2, "failure"))]})):
            with self.subTest(stages=stages):
                status, output, error, _ = self.run_gate(*stages)
                self.assertEqual((status, output), (1, ""), error)

    def test_the_gate_reads_every_page_of_the_branch_rules(self) -> None:
        # A is required on the first page and B on the second. Reading only the first page would accept the failed B.
        later = [[{"type": "deletion"}, status_rule({"context": "A"})], [status_rule({"context": "B"})]]
        status, output, log, _ = self.run_gate({"rules": later, "checks": [page(2, run("A"), run("B", conclusion="failure"))]})
        self.assertEqual((status, output), (1, ""), log)
        # Reading only the last page would accept the failed A, and refusing every answer with several pages would refuse this success.
        status, output, log, _ = self.run_gate({"rules": later, "checks": [page(2, run("A", conclusion="failure"), run("B"))]})
        self.assertEqual((status, output), (1, ""), log)
        status, output, log, _ = self.run_gate({"rules": later, "checks": [page(2, run("A"), run("B"))]})
        self.assertEqual((status, output), (0, "ready=true\n"), log)
        self.assertIn("Required checks passed: A, B", log)
        # A binding to one app on a later page is refused like one on the first page.
        # A binding to one app is refused on any page, also when the answer has only one page.
        for bound in ([[{"type": "deletion"}, status_rule({"context": "A"})], [status_rule({"context": "B", "integration_id": 15368})]],
                      [[{"type": "deletion"}, status_rule({"context": "A", "integration_id": 15368})], [status_rule({"context": "B"})]],
                      [[{"type": "deletion"}, status_rule({"context": "A", "integration_id": 15368}), status_rule({"context": "B"})]],
                      # The repository's own ruleset puts several checks into one rule.
                      [[status_rule({"context": "A"}, {"context": "B", "integration_id": 15368})]],
                      [[status_rule({"context": "A", "integration_id": 15368}, {"context": "B"})]]):
            with self.subTest(bound=bound):
                status, output, log, _ = self.run_gate({"rules": bound, "checks": [page(2, run("A"), run("B"))]})
                self.assertEqual((status, output), (1, ""), log)
                self.assertIn("Release gate failed: A required check is bound to an integration", log)

    def test_the_gate_asks_again_when_a_page_repeats_a_run(self) -> None:
        # B becomes required and both required checks appear successful, but the second page repeats run 30 with another
        # conclusion, so a run is missing. Only the next complete answer may be accepted.
        repeated = [page(4, run("A", 10), run("B", 20), run("C", 30, None)), page(4, run("C", 30))]
        status, output, log, _ = self.run_gate({"rules": required("A", "B"), "checks": repeated}, {"checks": [page(2, run("A", 11)), page(2, run("B", 21))]})
        self.assertEqual((status, output), (0, "ready=true\n"), log)
        self.assertIn("Release gate waits: The list of check runs is incomplete", log)

    def test_the_gate_ends_on_a_finished_check_without_success(self) -> None:
        for conclusion in ("skipped", "neutral", "timed_out", "action_required"):
            with self.subTest(conclusion=conclusion):
                status, output, log, _ = self.run_gate({"checks": [page(1, run("A", conclusion=conclusion))]})
                self.assertEqual((status, output), (1, ""), log)
                self.assertIn("Release gate failed: Required checks without success on this commit: A", log)

    def test_a_push_ends_without_an_upload_when_its_checks_fail(self) -> None:
        # Passing checks never ask for the newest commit, which would fail here.
        self.assertEqual(self.run_gate({}, event="push")[:2], (0, "ready=true\n"))
        failed = {"checks": [page(1, run("A", conclusion="failure"))]}
        replaced = "A newer commit on main replaced this one"
        for main, expected in ((COMMIT, 1), ("b" * 40, 0), (None, 1), ("", 1), ("null", 1)):
            with self.subTest(main=main):
                status, output, error, summary = self.run_gate(failed, event="push", main=main)
                self.assertEqual((status, output), (expected, ""), error)
                self.assertEqual(replaced in summary, expected == 0)
                self.assertNotIn("unexpected request", error)

    def fastlane_calls(self, lane: str, change: str = "") -> list[str]:
        """Runs a lane of the Fastfile with fastlane's actions and Apple's services replaced by recorders.

        The working tree is clean until the recorded action named by `change` runs, and dirty from then on, or from the start.
        With `project`, the build changes the Xcode project, and restoring the project afterwards leaves Git clean.
        """
        harness = """
            require "json"
            CALLS = []
            LANES = {}
            $dirty = ENV.fetch("CHANGE") == "start"
            module UI; def self.user_error!(message) = raise(message); def self.success(_) = nil; end
            module SharedValues; IPA_OUTPUT_PATH = :ipa; end
            Struct.new("Group", :id, :name, :is_internal_group, :has_access_to_all_builds)
            class FakeApp
              def id = "app"
              def get_beta_groups = [Struct::Group.new("group", "Internal", true, false)]
            end
            module Spaceship; module ConnectAPI
              module App; def self.find(_) = FakeApp.new; end
              module Build; def self.all(**) = raise("stopped after the upload"); end
            end; end
            %i[default_platform skip_docs desc before_all].each { |name| define_method(name) { |*| nil } }
            def platform(_) = yield
            def lane(name, &block)
              LANES[name] = block
              define_method(name) { |options = {}| block.call(options) }
            end
            def call(name, result = nil)
              CALLS << name
              $dirty = true if name == ENV.fetch("CHANGE")
              result
            end
            def ensure_git_status_clean
              CALLS << "ensure_git_status_clean"
              raise "Git repository is dirty" if $dirty
            end
            def sh(*arguments, **) = arguments[1] == "status" ? ($dirty ? " M Trove/App.swift" : "") : "commit"
            $project = "original"
            def lane_context = { ipa: $ipa }
            def app_store_connect_api_key(**) = call("app_store_connect_api_key")
            def get_version_number(**) = call("get_version_number", "1.0")
            def update_code_signing_settings(**)
              $project = "signed"
              call("update_code_signing_settings")
            end
            def build_app(output_directory:, output_name:, **)
              $project = "changed" if ENV.fetch("CHANGE") == "project"
              $ipa = File.join(output_directory, output_name)
              call("build_app")
            end
            def upload_to_app_store(**) = call("upload_to_app_store")
            def upload_to_testflight(ipa:, **) = call("upload_to_testflight #{ipa.delete_prefix(BUILD_DIRECTORY)}")
            source = File.read(ARGV.fetch(0)).sub(/^require "plist"$/, "")
            eval(source, binding, ARGV.fetch(0))
            # The Fastfile's own helpers read the signing files and the archive, which a test does not have.
            def distribution_profile = { "TeamIdentifier" => ["TEAM"], "Name" => "Profile" }
            def write_distribution_entitlements(_) = ["Distribution.entitlements", {}]
            def inspect_ipa(_) = [{ "Version" => "1.0" }, {}]
            def record(title, values) = CALLS << "#{title}: #{values['Commit']}"
            def require_values(*) = nil
            def Dir.mktmpdir(prefix, directory) = "#{directory}/#{prefix}unique"
            def File.binread(_) = $project
            def File.binwrite(_, contents) = ($project = contents)
            begin
              LANES.fetch(ARGV.fetch(1).to_sym).call({ build_number: "1", hostname: "study.example.org", group: "Internal" })
            rescue RuntimeError => error
              CALLS << error.message
            end
            puts JSON.generate(CALLS)
        """
        result = subprocess.run(["ruby", "-e", harness, str(ROOT / "TroveiOS/fastlane/Fastfile"), lane], capture_output=True, text=True,
                                env={"PATH": os.environ["PATH"], "CHANGE": change, "APP_STORE_CONNECT_API_KEY_ID": "key",
                                     "APP_STORE_CONNECT_ISSUER_ID": "issuer", "APP_STORE_CONNECT_API_KEY_BASE64": "content"})
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def test_uploads_require_a_working_tree_that_stays_clean(self) -> None:
        check, dirty = "ensure_git_status_clean", "Git repository is dirty"
        sign_in = ["app_store_connect_api_key"]
        listing = [check, *sign_in, "get_version_number", check, "upload_to_app_store"]
        for lane in ("upload_metadata", "upload_store_screenshots"):
            with self.subTest(lane=lane):
                self.assertEqual(self.fastlane_calls(lane), listing)
                # Changes made before the first check, during the sign-in or while the version is read stop the upload.
                self.assertEqual(self.fastlane_calls(lane, "start"), [check, dirty])
                self.assertEqual(self.fastlane_calls(lane, "app_store_connect_api_key"), [check, *sign_in, "get_version_number", check, dirty])
                self.assertEqual(self.fastlane_calls(lane, "get_version_number"), [check, *sign_in, "get_version_number", check, dirty])
        build = ["update_code_signing_settings", "build_app"]
        # The upload reads exactly the IPA of this archive.
        self.assertEqual(self.fastlane_calls("deploy"), [check, *sign_in, check, *build, "Signed Build: commit", check,
                                                         "upload_to_testflight /archive-1-unique/Trove.ipa", "stopped after the upload"])
        # A change during the sign-in and group lookup stops the archive, and a change during the build stops the upload.
        self.assertEqual(self.fastlane_calls("deploy", "start"), [check, dirty])
        self.assertEqual(self.fastlane_calls("deploy", "app_store_connect_api_key"), [check, *sign_in, check, dirty])
        self.assertEqual(self.fastlane_calls("deploy", "build_app"), [check, *sign_in, check, *build, "Signed Build: commit", check, dirty])
        # A change to the project during the build is refused before the restore would hide it from Git.
        self.assertEqual(self.fastlane_calls("deploy", "project"), [check, *sign_in, check, *build, "The Xcode project changed during the build."])
        # A rehearsal archives local changes and names them in its record.
        self.assertEqual(self.fastlane_calls("archive"), [*build, "Signed Build: commit"])
        self.assertEqual(self.fastlane_calls("archive", "start"), [*build, "Signed Build: commit with local changes"])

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
        # A valid value must come back unchanged, and an invalid one must raise, so a substituted value fails too.
        validator = """
            source = File.read(ARGV.fetch(0))
            eval(source[/^HOSTNAME_FORMAT = .*$/] + "\\n" + source[/^def required_option\\(.*?^end$/m])
            class Refused < StandardError; end
            module UI; def self.user_error!(message) = raise(Refused, message); end
            $stdin.each_line(chomp: true) do |value|
              puts(begin; "returned #{required_option({ hostname: value }, :hostname, HOSTNAME_FORMAT).inspect}"; rescue Refused; "refused"; end)
            end
        """
        results = subprocess.run(["ruby", "-e", validator, str(ROOT / "TroveiOS/fastlane/Fastfile")], capture_output=True, text=True,
                                 input="".join(f"{hostname}\n" for hostname, _ in cases), check=True).stdout.splitlines()
        self.assertEqual(results, [f'returned "{hostname}"' if valid else "refused" for hostname, valid in cases])
        # The approved values reach the signed jobs only through the step output, which must repeat them unchanged.
        self.assertEqual(step["env"], {"HOSTNAME_VALUE": "${{ vars.TROVE_APP_HOSTNAME }}", "GROUP_VALUE": "${{ vars.TESTFLIGHT_GROUP }}",
                                       "OPERATION": "${{ needs.plan.outputs.release }}"})
        groups = (("Internal Testers", True), ("Beta-Group 2", True), ("QA", True), ("Internal;Testers", False), ("-Beta", False), ("", False))
        for (hostname, valid_hostname), (group, valid_group) in [*((case, groups[0]) for case in cases), *((cases[0], group) for group in groups[1:])]:
            with self.subTest(hostname=hostname, group=group), tempfile.TemporaryDirectory() as directory:
                output = Path(directory) / "output"
                result = subprocess.run(["bash", "-e", "-c", step["run"]], cwd=ROOT, capture_output=True, text=True, env={
                    "PATH": os.environ["PATH"], "HOSTNAME_VALUE": hostname, "GROUP_VALUE": group, "OPERATION": "testflight",
                    "GITHUB_SHA": COMMIT, "GITHUB_RUN_NUMBER": "1", "GITHUB_OUTPUT": str(output),
                    "GITHUB_STEP_SUMMARY": f"{directory}/summary"})
                valid = valid_hostname and valid_group
                self.assertEqual(result.returncode == 0, valid, result.stdout + result.stderr)
                self.assertEqual(output.read_text() if output.exists() else "", f"hostname={hostname}\ngroup={group}\n" if valid else "")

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
        # Every job would inherit a workflow-level environment, and this workflow needs none.
        self.assertNotIn("env", self.workflow)
        self.assertFalse(names_secrets({key: value for key, value in self.workflow.items() if key != "jobs"}))
        for name in ("plan", "dry-run", "gate"):
            self.assertFalse(names_secrets(self.jobs[name]), name)
            self.assertNotIn("environment", {*self.jobs[name], *self.jobs[name].get("with", {})})
        for name, (condition, environment, secrets, lane) in expected.items():
            with self.subTest(job=name):
                job = self.jobs[name]
                self.assertEqual(job["needs"], ["plan", "gate"])
                self.assertEqual(job["if"], f"github.run_attempt == 1 && needs.gate.outputs.ready == 'true' && {condition}")
                self.assertEqual(job["uses"], "SchmiedmayerLab/.github/.github/workflows/xcode-deploy.yml@7e1b85d9085e05dd86e879660720383c041f9423")
                self.assertEqual(job["secrets"], {secret: f"${{{{ secrets.{secret} }}}}" for secret in secrets})
                self.assertEqual(job["with"]["environment"], environment)
                self.assertEqual(job["with"].get("setup_signing", False), name != "listing")
                self.assertEqual(job["with"]["runs_on_labels"], '["xcode-27"]')
                self.assertEqual(job["with"]["command"], f'test "$RUNNER_ENVIRONMENT" = github-hosted && fastlane {lane}')


if __name__ == "__main__":
    unittest.main()
