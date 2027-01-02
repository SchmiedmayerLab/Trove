#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Exercise the workflow's final gate, including selection and dependency failures."""

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/check-ci-results.py"
SPEC = importlib.util.spec_from_file_location("ci_results", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
GATE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(GATE)

SELECTORS = ("api", "participant", "server", "web", "ios", "ios_ui", "infrastructure", "devstack")
JOBS = ("changes", "api", "api-macos", "server", "web", "ios", "ios-ui", "infrastructure",
        "dev-stack", "native-line-coverage", "coverage", "secret-scan", "vulnerability-scan")
EXPECTED = {
    "api": {"api", "api-macos", "coverage"},
    "participant": {"api-macos"},
    "server": {"server", "dev-stack", "coverage"},
    "web": {"web", "dev-stack", "coverage"},
    "ios": {"ios", "native-line-coverage", "coverage"},
    "ios_ui": {"ios-ui", "native-line-coverage", "coverage"},
    "infrastructure": {"infrastructure", "dev-stack", "coverage"},
    "devstack": {"dev-stack", "coverage"},
}


def fixture(selected: tuple[str, ...] = ()) -> dict[str, dict[str, object]]:
    required = {"changes", "secret-scan", "vulnerability-scan"}.union(*(EXPECTED[name] for name in selected))
    jobs: dict[str, dict[str, object]] = {
        name: {"result": "success" if name in required else "skipped"} for name in JOBS
    }
    jobs["changes"]["outputs"] = {**{name: "true" if name in selected else "false" for name in SELECTORS},
                                  "candidate": "false"}
    return jobs


def candidate_fixture() -> dict[str, dict[str, object]]:
    # The workflow selects every hosted component for a requested commit and none of the Apple jobs.
    hosted = ("api", "server", "web", "infrastructure", "devstack")
    jobs = fixture(hosted)
    for name in ("api-macos", "coverage"):
        jobs[name]["result"] = "skipped"
    jobs["changes"]["outputs"].update(candidate="true", revision="a" * 40)
    return jobs


class CIResultTests(unittest.TestCase):
    def test_documentation_only_change_does_not_require_unselected_tests(self) -> None:
        self.assertEqual(GATE.verify(fixture()), ["changes", "secret-scan", "vulnerability-scan"])

    def test_every_selection_combination_requires_its_transitive_checks(self) -> None:
        for mask in range(1 << len(SELECTORS)):
            selected = tuple(name for index, name in enumerate(SELECTORS) if mask & (1 << index))
            with self.subTest(selected=selected):
                required = {"changes", "secret-scan", "vulnerability-scan"}.union(*(EXPECTED[name] for name in selected))
                self.assertEqual(set(GATE.verify(fixture(selected))), required)

    def test_selected_failure_cancellation_or_skip_never_passes(self) -> None:
        for name in JOBS:
            for result in ("failure", "cancelled", "skipped"):
                with self.subTest(job=name, result=result):
                    jobs = fixture(SELECTORS)
                    jobs[name]["result"] = result
                    with self.assertRaises(ValueError):
                        GATE.verify(jobs)

    def test_extra_success_is_safe_but_unselected_failure_is_not(self) -> None:
        for name in JOBS[1:]:
            for result in ("success", "failure", "cancelled"):
                with self.subTest(job=name, result=result):
                    jobs = fixture()
                    jobs[name]["result"] = result
                    if result == "success":
                        self.assertEqual(GATE.verify(jobs), ["changes", "secret-scan", "vulnerability-scan"])
                    else:
                        with self.assertRaises(ValueError):
                            GATE.verify(jobs)

    def test_missing_extra_and_malformed_jobs_fail_closed(self) -> None:
        for name in JOBS:
            jobs = fixture()
            del jobs[name]
            with self.subTest(missing=name), self.assertRaises(ValueError):
                GATE.verify(jobs)
            for result in (None, True, 0, [], {}, "", "pending", "neutral"):
                jobs = fixture()
                jobs[name]["result"] = result
                with self.subTest(job=name, result=result), self.assertRaises(ValueError):
                    GATE.verify(jobs)
        with self.assertRaises(ValueError):
            GATE.verify({**fixture(), "unexpected": {"result": "success"}})
        for value in (None, [], "", 0, {**fixture(), "api": None}):
            with self.subTest(value=value), self.assertRaises(ValueError):
                GATE.verify(value)

    def test_missing_or_noncanonical_selectors_fail_closed(self) -> None:
        names = (*SELECTORS, "candidate")
        for name in names:
            for value in (None, True, False, 0, 1, [], {}, "", "True", "FALSE", "true "):
                jobs = fixture()
                jobs["changes"]["outputs"] = {
                    selector: value if selector == name else "false" for selector in names
                }
                with self.subTest(selector=name, value=value), self.assertRaises(ValueError):
                    GATE.verify(jobs)
            jobs = fixture()
            jobs["changes"]["outputs"] = {selector: "false" for selector in names if selector != name}
            with self.subTest(missing=name), self.assertRaises(ValueError):
                GATE.verify(jobs)
        for outputs in (None, [], {}, {**dict.fromkeys(names, "false"), "unexpected": "false"}):
            jobs = fixture()
            jobs["changes"]["outputs"] = outputs
            with self.subTest(outputs=outputs), self.assertRaises(ValueError):
                GATE.verify(jobs)

    def test_requested_revision_requires_hosted_jobs_and_skips_self_hosted_jobs(self) -> None:
        self.assertEqual(GATE.verify(candidate_fixture()), [
            "api", "changes", "dev-stack", "infrastructure", "secret-scan", "server", "vulnerability-scan", "web"])
        for name in ("api", "server", "web", "infrastructure", "dev-stack", "secret-scan", "vulnerability-scan"):
            jobs = candidate_fixture()
            jobs[name]["result"] = "skipped"
            with self.subTest(skipped=name), self.assertRaises(ValueError):
                GATE.verify(jobs)
        for name in GATE.SELF_HOSTED:
            jobs = candidate_fixture()
            jobs[name]["result"] = "success"
            with self.subTest(ran=name), self.assertRaises(ValueError):
                GATE.verify(jobs)
        for selector in ("participant", "ios", "ios_ui"):
            jobs = candidate_fixture()
            jobs["changes"]["outputs"][selector] = "true"
            with self.subTest(selected=selector), self.assertRaises(ValueError):
                GATE.verify(jobs)
        for revision in (None, "", "a" * 39, "A" * 40, "main", 1):
            jobs = candidate_fixture()
            jobs["changes"]["outputs"]["revision"] = revision
            with self.subTest(revision=revision), self.assertRaises(ValueError):
                GATE.verify(jobs)
        jobs = candidate_fixture()
        del jobs["changes"]["outputs"]["revision"]
        with self.assertRaises(ValueError):
            GATE.verify(jobs)
        # Without a requested commit an empty revision output is accepted, but a commit is not.
        jobs = fixture()
        jobs["changes"]["outputs"]["revision"] = ""
        GATE.verify(jobs)
        jobs["changes"]["outputs"]["revision"] = "a" * 40
        with self.assertRaises(ValueError):
            GATE.verify(jobs)

    def test_cli_preserves_failure_status_and_does_not_echo_untrusted_payload(self) -> None:
        for payload, expected in ((json.dumps(fixture(SELECTORS)), 0), ("private-malformed-input", 1),
                                  (json.dumps({}), 1), (json.dumps(fixture()), 0)):
            with self.subTest(expected=expected):
                result = subprocess.run([sys.executable, str(SCRIPT)], input=payload,
                                        text=True, capture_output=True, timeout=10, check=False)
                self.assertEqual(result.returncode, expected, result.stderr)
                self.assertNotIn("private-malformed-input", result.stdout + result.stderr)

    def test_actual_workflow_wires_the_complete_gate(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/build-and-test.yml").read_text())
        jobs = workflow["jobs"]
        gate = jobs["verification"]
        self.assertEqual(set(gate["needs"]), set(JOBS))
        self.assertEqual(gate["if"], "always()")
        self.assertEqual(gate["runs-on"], "ubuntu-24.04")
        self.assertEqual(set(jobs["changes"]["outputs"]), {*SELECTORS, "candidate", "revision"})
        step = gate["steps"][-1]
        self.assertEqual(step["env"]["TROVE_CI_NEEDS"], "${{ toJSON(needs) }}")
        self.assertIn("set -euo pipefail", step["run"])
        self.assertIn("python3 scripts/check-ci-results.py", step["run"])
        self.assertEqual(set(jobs) - {"verification", "publish-images", "deploy"}, set(JOBS))
        for selector, job in (("api", "api"), ("server", "server"), ("web", "web"),
                              ("ios", "ios"), ("ios_ui", "ios-ui"), ("infrastructure", "infrastructure")):
            self.assertEqual(jobs[job]["needs"], "changes")
            self.assertEqual(jobs[job]["if"], f"needs.changes.outputs.{selector} == 'true'")
        native = jobs["api-macos"]
        self.assertEqual(" ".join(native["if"].split()), "!inputs.revision && "
                         "(needs.changes.outputs.api == 'true' || needs.changes.outputs.participant == 'true')")
        participant = next(step for step in native["steps"] if step.get("working-directory") == "TroveParticipant")
        self.assertEqual(participant["if"], "needs.changes.outputs.participant == 'true'")
        self.assertEqual(participant["run"], "swift test --force-resolved-versions")
        self.assertEqual(jobs["dev-stack"]["needs"], "changes")
        self.assertEqual(" ".join(jobs["dev-stack"]["if"].split()), " || ".join(
            f"needs.changes.outputs.{name} == 'true'" for name in ("server", "web", "infrastructure", "devstack")
        ))
        self.assertEqual(set(jobs["publish-images"]["needs"]), {"changes", "verification", "dev-stack"})
        self.assertIn("always() && !inputs.revision &&", " ".join(jobs["coverage"]["if"].split()))

    def test_deployment_follows_publication_in_the_dev_environment(self) -> None:
        workflows = ROOT / ".github/workflows"
        jobs = yaml.safe_load((workflows / "build-and-test.yml").read_text())["jobs"]
        deploy = jobs["deploy"]
        self.assertEqual(set(deploy["needs"]), {"changes", "publish-images"})
        # Which refs may deploy is decided by the dev environment, not by the workflow.
        self.assertEqual(" ".join(deploy["if"].split()), "!cancelled() && needs.publish-images.result == 'success' && "
                         "vars.TROVE_DEPLOYMENT_ENABLED == 'true' && "
                         "(github.event_name == 'push' || (github.event_name == 'workflow_dispatch' && inputs.deploy))")
        self.assertEqual(deploy["uses"], "./.github/workflows/deploy.yml")
        self.assertEqual(deploy["with"], {"environment": "dev", "revision": "${{ needs.changes.outputs.revision }}",
                                          "skip-earlier": "${{ github.event_name == 'push' }}",
                                          "evidence-artifact-id": "${{ needs.publish-images.outputs.evidence-artifact-id }}"})
        self.assertEqual(deploy["permissions"], {"contents": "read", "id-token": "write"})

        source = (workflows / "deploy.yml").read_text()
        job = yaml.safe_load(source)["jobs"]["deploy"]
        self.assertEqual(job["environment"]["name"], "${{ inputs.environment }}")
        self.assertEqual(job["concurrency"], {"group": "deploy-${{ inputs.environment }}", "cancel-in-progress": False})
        self.assertEqual(job["permissions"], {"contents": "read", "id-token": "write"})
        self.assertNotIn("if", job)
        self.assertTrue(job["runs-on"].startswith("ubuntu-"))
        steps = job["steps"]
        evidence = next(step for step in steps if "download-artifact" in step.get("uses", ""))
        guard = steps[steps.index(evidence) - 1]
        self.assertEqual(guard["env"], {"EVIDENCE_ARTIFACT_ID": "${{ inputs.evidence-artifact-id }}"})
        self.assertIn('=~ ^[0-9]+$ ]]', guard["run"])
        plan = next(step for step in steps if step.get("id") == "plan")
        self.assertEqual(plan["env"]["SKIP_EARLIER"], "${{ inputs.skip-earlier }}")
        self.assertIn("options+=(--skip-earlier)", plan["run"])
        self.assertTrue(all(step.get("if") for step in steps[steps.index(plan) + 1:]))
        # Nothing runs between the comparison of the release tag and the deployment.
        invoke = next(step for step in steps if "deploy_candidate.py invoke" in step.get("run", ""))
        tag = steps[steps.index(invoke) - 1]
        self.assertEqual(tag["if"], "inputs.tag-object != ''")
        self.assertEqual(tag["env"]["TAG_OBJECT"], "${{ inputs.tag-object }}")
        self.assertIn('"$current" != "$TAG_OBJECT"', tag["run"])
        self.assertEqual(evidence["with"]["artifact-ids"], "${{ inputs.evidence-artifact-id }}")
        self.assertNotIn("name", evidence["with"])
        credentials = next(step for step in job["steps"] if "configure-aws-credentials" in step.get("uses", ""))
        role_check = steps[steps.index(credentials) - 1]
        self.assertEqual(credentials["if"], "steps.plan.outputs.action == 'deploy' || inputs.tag-object != ''")
        # Every release ends with the confirmation of its images, also when the instance already served the commit.
        self.assertEqual(invoke["if"], "steps.plan.outputs.action == 'deploy'")
        self.assertIn("deploy_candidate.py verify", steps[-2]["run"])
        # The complete step, so an allowed failure, such as continue-on-error or an added "|| true", or another request is found.
        self.assertIn('--request "$RUNNER_TEMP/request.json" --output', plan["run"])
        self.assertEqual({key: value for key, value in steps[-1].items() if key != "name"}, {
            "if": "inputs.tag-object != ''",
            "env": {"DEPLOY_FUNCTION": "trove-${{ inputs.environment }}-deploy"},
            "run": 'python3 -B TroveInfrastructure/tools/deploy_candidate.py confirm --function "$DEPLOY_FUNCTION" \\\n'
                   '  --request "$RUNNER_TEMP/request.json"\n'})
        self.assertNotIn("continue-on-error", job)
        self.assertFalse([step for step in steps if "continue-on-error" in step])
        self.assertNotIn("defaults", yaml.safe_load(source))
        self.assertEqual(role_check["if"], credentials["if"])
        self.assertEqual(role_check["env"], {
            "AWS_DEPLOY_ROLE_ARN": credentials["with"]["role-to-assume"],
            "DEPLOY_ENVIRONMENT": "${{ inputs.environment }}",
        })
        for role, expected in (
            ("", 1),
            ("trove-dev-github-deploy", 1),
            ("arn:unknown:iam::000000000000:role/trove-dev-github-deploy", 1),
            ("arn:aws:iam::000000000000:role/unfinished/", 1),
            ("arn:aws:iam::000000000000:role/trove-dev:github-deploy", 1),
            ("arn:aws:iam::000000000000:role/trove-staging-github-deploy", 1),
            ("arn:aws:iam::000000000000:role/trove-dev-github-deploy ", 1),
            ("arn:aws:iam::000000000000:role/trove-dev-github-deploy", 0),
        ):
            with self.subTest(role=role):
                result = subprocess.run(
                    ["bash", "-c", role_check["run"]],
                    env={"AWS_DEPLOY_ROLE_ARN": role, "DEPLOY_ENVIRONMENT": "dev"},
                    capture_output=True, text=True,
                )
                self.assertEqual(result.returncode, expected)
                output = result.stdout + result.stderr
                if role:
                    self.assertNotIn(role, output)
                self.assertNotIn("000000000000", output)
                if expected:
                    self.assertIn("valid AWS_DEPLOY_ROLE_ARN secret", output)
                else:
                    self.assertEqual(output, "")
        for environment, expected in (("staging", 0), ("prod", 0), ("a", 1), ("dev-test", 1), ("bad/name", 1), ("A1", 1)):
            with self.subTest(environment=environment):
                result = subprocess.run(
                    ["bash", "-c", role_check["run"]],
                    env={
                        "AWS_DEPLOY_ROLE_ARN": f"arn:aws:iam::000000000000:role/trove-{environment}-github-deploy",
                        "DEPLOY_ENVIRONMENT": environment,
                    },
                    capture_output=True, text=True,
                )
                self.assertEqual(result.returncode, expected)
                output = result.stdout + result.stderr
                self.assertNotIn("000000000000", output)
                if expected:
                    self.assertIn("deployment environment name must match the AWS account setup", output)
                else:
                    self.assertEqual(output, "")
        self.assertRegex(credentials["uses"], r"@[0-9a-f]{40}$")
        self.assertEqual(credentials["with"]["role-to-assume"], "${{ secrets.AWS_DEPLOY_ROLE_ARN }}")
        self.assertIs(credentials["with"]["mask-aws-account-id"], True)
        # The workflow reaches the cloud only through the deployment function.
        for forbidden in ("kubectl", "eks ", "aws-access-key-id", "github.actor", "github.ref"):
            self.assertNotIn(forbidden, source)

    def test_linux_workflow_installs_the_execution_verifier_runtime(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/swift-package.yml").read_text())
        for name in ("test", "real-store-build", "postgres"):
            with self.subTest(job=name):
                commands = "\n".join(step.get("run", "") for step in workflow["jobs"][name]["steps"])
                installs = [line for line in commands.splitlines() if "apt-get install" in line]
                self.assertEqual(len(installs), 1)
                self.assertIn("python3", installs[0].split())
                self.assertIn("libsqlite3-dev", installs[0].split())

    def test_real_store_lane_requires_full_validator_execution_and_isolation(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/swift-package.yml").read_text())
        steps = workflow["jobs"]["postgres"]["steps"]
        commands = "\n".join(step.get("run", "") for step in steps)
        for required in ("--include-lifecycle-corpus", "--env TROVE_REQUIRE_FULL_VALIDATOR=1",
                         "--env TROVE_TEST_VALIDATOR_ASSETS=", "--env TROVE_TEST_LIFECYCLE_CORPUS=",
                         "--env FHIR_VALIDATOR_URL=", "--env FHIR_VALIDATOR_IDENTITY",
                         "--env TROVE_TEST_CLI_PATH=", "bash scripts/check server-test-shard",
                         "TROVE_RECOVERY_POSTGRES_DOCKER=1", "-p test_recovery_artifact_sql.py",
                         "TROVE_OPERATOR_POSTGRES_DOCKER=1", "-p test_database_operator_transport.py",
                         "docker network create --internal", "--publish 127.0.0.1:18080:8080",
                         "--read-only", "--cap-drop ALL", "--security-opt no-new-privileges"):
            self.assertIn(required, commands)
        logs = {"test_offline_validator.py": "offline-validator", "test_recovery_artifact_sql.py": "artifact-query",
                "test_database_operator_transport.py": "operator-transport"}
        job = workflow["jobs"]["postgres"]
        self.assertIn(1, job["strategy"]["matrix"]["shard"])
        self.assertNotIn("continue-on-error", job)
        for pattern, log in logs.items():
            with self.subTest(tests=pattern):
                step = next(step for step in steps if f"-p {pattern} -v" in step.get("run", ""))
                # Each check runs on the first shard, and its failure fails the job.
                self.assertEqual(step["if"], "matrix.shard == 1")
                self.assertEqual(step["shell"], "bash")
                self.assertNotIn("continue-on-error", step)
                run = step["run"]
                # Complete lines, so a comment or an added "|| true" is found.
                lines = [line.strip() for line in run.splitlines()]
                self.assertEqual(lines[0], "set -euo pipefail")
                self.assertTrue(lines[-4].endswith(f'-p {pattern} -v 2>&1 | tee "$RUNNER_TEMP/{log}.log"'), lines[-4])
                self.assertTrue(lines[-3].startswith("#"), lines[-3])
                self.assertEqual(lines[-2:], [f"""grep -qE '^Ran [1-9][0-9]* test' "$RUNNER_TEMP/{log}.log\"""",
                                              f"""if grep -q 'skipped' "$RUNNER_TEMP/{log}.log"; then exit 1; fi"""])
                # The step as the runner executes it, with stand-ins for python3 and docker that print a test result.
                for output, status, expected in (("Ran 3 tests in 0.1s\n\nOK", 0, 0),
                                                 ("Ran 3 tests in 0.1s\n\nFAILED (failures=1)", 1, 1),
                                                 ("Ran 3 tests in 0.1s\n\nOK (skipped=1)", 0, 1),
                                                 ("Ran 0 tests in 0.0s\n\nNO TESTS RAN", 0, 1)):
                    with self.subTest(output=output), tempfile.TemporaryDirectory() as directory:
                        for name in ("python3", "docker"):
                            stand_in = Path(directory) / name
                            stand_in.write_text('#!/bin/bash\nprintf \'%b\\n\' "$RESULT" >&2\nexit "$STATUS"\n')
                            stand_in.chmod(0o755)
                        (Path(directory) / "step.sh").write_text(run)
                        result = subprocess.run(
                            ["bash", "--noprofile", "--norc", "-eo", "pipefail", str(Path(directory) / "step.sh")],
                            env={"PATH": f"{directory}:/usr/bin:/bin", "RUNNER_TEMP": directory, "GITHUB_WORKSPACE": directory,
                                 "FHIR_VALIDATOR_IMAGE": "sha256:" + "0" * 64, "RESULT": output, "STATUS": str(status)},
                            capture_output=True, text=True)
                        self.assertEqual(result.returncode != 0, bool(expected), result.stderr)
        self.assertEqual(commands.count("unittest discover"), len(logs))
        build = "\n".join(step.get("run", "") for step in workflow["jobs"]["real-store-build"]["steps"])
        self.assertIn("--product trove", build)
        self.assertIn("bash scripts/check server-test-build", build)
        cleanup = steps[-1]
        self.assertEqual(cleanup["if"], "always()")
        self.assertIn('"$VALIDATOR_CONTAINER"', cleanup["run"])
        self.assertIn('docker network rm "$VALIDATOR_NETWORK"', cleanup["run"])

    def test_ruleset_requires_the_aggregate_not_conditionally_skipped_components(self) -> None:
        ruleset = json.loads((ROOT / ".github/rulesets/main.json").read_text())
        rule = next(rule for rule in ruleset["rules"] if rule["type"] == "required_status_checks")
        contexts = {check["context"] for check in rule["parameters"]["required_status_checks"]}
        workflow = yaml.safe_load((ROOT / ".github/workflows/build-and-test.yml").read_text())
        self.assertIn(workflow["jobs"]["verification"]["name"], contexts)
        self.assertFalse(contexts.intersection({"API / Swift Test", "Server / Swift Test", "Web / Lint & Build"}))
        self.assertTrue(rule["parameters"]["strict_required_status_checks_policy"])
        self.assertNotIn("bypass_actors", ruleset)

    def test_public_repository_scanning_is_unconditional_and_required(self) -> None:
        ruleset = json.loads((ROOT / ".github/rulesets/main.json").read_text())
        rules = {rule["type"]: rule for rule in ruleset["rules"]}
        contexts = {check["context"] for check in rules["required_status_checks"]["parameters"]["required_status_checks"]}
        self.assertIn("required_signatures", rules)
        self.assertIn("required_linear_history", rules)
        for filename, job_id in (("codeql.yml", "analyze"), ("static-analysis.yml", "codeql")):
            workflow = yaml.safe_load((ROOT / ".github/workflows" / filename).read_text())
            # PyYAML's YAML 1.1 reader interprets the unquoted workflow key 'on' as True.
            self.assertIsNone(workflow[True]["pull_request"])
            job = workflow["jobs"][job_id]
            self.assertNotIn("if", job)
            self.assertNotIn("needs", job)
            if job_id == "codeql":
                self.assertEqual(json.loads(job["with"]["runsonlabels"]), ["macos-26"])
                self.assertEqual(job["with"]["xcodeversion"], "26.6")
                self.assertTrue(job["with"]["codeql"])
                self.assertEqual(job["with"]["destination"], "generic/platform=iOS Simulator")
                self.assertIn(f'{job["name"]} / {job["with"]["job_name"]}', contexts)
            else:
                self.assertIn(job["name"], contexts)
                init = next(step for step in job["steps"] if step.get("name") == "Initialize CodeQL")
                languages = {value.strip() for value in init["with"]["languages"].split(",")}
                self.assertEqual(languages, {"javascript-typescript", "python", "actions"})

    def test_fork_runner_routing_and_simulator_runtime_are_explicit(self) -> None:
        jobs = yaml.safe_load((ROOT / ".github/workflows/build-and-test.yml").read_text())["jobs"]
        self.assertEqual(jobs["ios"]["with"]["destination"],
                         "platform=iOS Simulator,name=iPhone 18 Pro,OS=27.2")
        ui_test = next(step["run"] for step in jobs["ios-ui"]["steps"]
                       if step.get("id") == "real-stack-ui")
        prepare = next(step["run"] for step in jobs["ios-ui"]["steps"]
                       if step.get("id") == "simulator")
        self.assertIn("com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro", prepare)
        self.assertIn("com.apple.CoreSimulator.SimRuntime.iOS-27-2", prepare)
        self.assertIn('platform=iOS Simulator,id=$TROVE_UI_SIMULATOR', ui_test)
        self.assertNotIn("--show-sdk-version", ui_test)
        self.assertEqual(jobs["coverage"]["runs-on"], "ubuntu-24.04")
        for runner in (jobs["ios"]["with"]["runsonlabels"], jobs["ios-ui"]["runs-on"],
                       jobs["native-line-coverage"]["runs-on"]):
            self.assertIn("github.event.pull_request.head.repo.full_name != github.repository", runner)
            self.assertIn("'[\"xcode-27\"]' || '[\"self-hosted\", \"macOS\"]'", runner)


if __name__ == "__main__":
    unittest.main()
