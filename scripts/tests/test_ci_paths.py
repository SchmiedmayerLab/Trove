#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Check the workflow's path ownership without another selection configuration."""

from pathlib import Path
import unittest
import xml.etree.ElementTree as ET

import yaml


ROOT = Path(__file__).resolve().parents[2]
SELECTORS = {"api", "participant", "server", "web", "ios", "ios_ui", "infrastructure", "devstack"}


class CIPathTests(unittest.TestCase):
    def test_reusable_xcode_jobs_select_shared_schemes(self) -> None:
        schemes = set()
        for filename in ("build-and-test.yml", "static-analysis.yml"):
            workflow = yaml.safe_load((ROOT / ".github/workflows" / filename).read_text())
            for job in workflow["jobs"].values():
                if scheme := job.get("with", {}).get("scheme"):
                    schemes.add(scheme)
        self.assertTrue(schemes, "No CI Xcode schemes were checked")
        for scheme in schemes:
            with self.subTest(scheme=scheme):
                path = ROOT / "TroveiOS/Trove.xcodeproj/xcshareddata/xcschemes" / f"{scheme}.xcscheme"
                self.assertTrue(path.is_file(), f"CI scheme {scheme} must be shared, not generated in local user data")
                self.assertEqual(ET.parse(path).getroot().tag, "Scheme")

    def test_validator_cache_is_verified_before_image_builds(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/dev-stack.yml").read_text())
        steps = workflow["jobs"]["smoke-test"]["steps"]
        cache = next(step for step in steps if step.get("name") == "Restore pinned public validator artifacts")
        self.assertIn("hashFiles('TroveInfrastructure/validator/manifest.json')", cache["with"]["key"])
        fetch = next(step for step in steps if step.get("name") == "Fetch and verify pinned validator artifacts")
        self.assertNotIn("if", fetch)
        self.assertIn("validator/fetch.py", fetch["run"])
        build = next(step for step in steps if step.get("name") == "Build the server and web images")
        self.assertLess(steps.index(fetch), steps.index(build))

    def test_ui_test_owns_its_simulator_and_retains_raw_logs(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/build-and-test.yml").read_text())
        steps = workflow["jobs"]["ios-ui"]["steps"]
        prepare = next(step for step in steps if step.get("id") == "simulator")
        self.assertEqual(prepare["timeout-minutes"], 5)
        self.assertIn("xcrun simctl create", prepare["run"])
        self.assertLess(prepare["run"].index('echo "udid='), prepare["run"].index("xcrun simctl boot"))
        self.assertIn('xcrun simctl bootstatus "$udid" -b', prepare["run"])
        test = next(step for step in steps if step.get("id") == "real-stack-ui")
        self.assertEqual(test["env"]["TROVE_UI_SIMULATOR"], "${{ steps.simulator.outputs.udid }}")
        self.assertIn('-destination "platform=iOS Simulator,id=$TROVE_UI_SIMULATOR"', test["run"])
        self.assertIn('tee "$RUNNER_TEMP/trove-ui-xcodebuild.log" | xcbeautify', test["run"])
        cleanup = next(step for step in steps if step.get("name") == "Remove the job's UI-test simulator")
        self.assertEqual(cleanup["if"], "always() && steps.simulator.outputs.udid != ''")
        self.assertIn('xcrun simctl delete "$TROVE_UI_SIMULATOR"', cleanup["run"])
        self.assertNotIn("delete all", cleanup["run"])

    def test_ui_checks_queue_without_replacing_other_pull_requests(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/build-and-test.yml").read_text())
        self.assertEqual(workflow["jobs"]["ios-ui"]["concurrency"], {
            "group": "trove-ios-real-stack", "queue": "max"
        })
        configuration = yaml.safe_load((ROOT / ".github/actionlint.yaml").read_text())
        self.assertEqual(configuration, {"paths": {".github/workflows/build-and-test.yml": {
            "ignore": ['^unexpected key "queue" for "concurrency" section\\.']
        }}})

    def test_weekly_and_manual_runs_bypass_path_selection_without_publishing(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/build-and-test.yml").read_text())
        # PyYAML's YAML 1.1 loader reads the unquoted workflow key `on` as True.
        triggers = workflow[True]
        self.assertEqual(triggers["schedule"], [{"cron": "17 6 * * 0"}])
        self.assertEqual(set(triggers["workflow_dispatch"]["inputs"]), {"revision", "publish", "deploy"})
        self.assertIs(triggers["workflow_dispatch"]["inputs"]["publish"]["default"], False)
        self.assertIs(triggers["workflow_dispatch"]["inputs"]["deploy"]["default"], False)
        changes = workflow["jobs"]["changes"]
        selection = "github.event_name == 'schedule' || github.event_name == 'workflow_dispatch' || steps.filter.outputs."
        for name in SELECTORS:
            expected = "${{ " + selection + name + " }}"
            if name in ("participant", "ios", "ios_ui"):
                # A requested commit never selects the jobs on self-hosted macOS runners.
                expected = "${{ !inputs.revision && (" + selection + name + ") }}"
            self.assertEqual(changes["outputs"][name], expected)
        step = next(step for step in changes["steps"] if step.get("id") == "filter")
        self.assertEqual(step["if"], "github.event_name != 'schedule' && github.event_name != 'workflow_dispatch'")
        condition = " ".join(workflow["jobs"]["publish-images"]["if"].split())
        self.assertEqual(condition, "!cancelled() && needs.verification.result == 'success' && "
                         "needs.dev-stack.result == 'success' && "
                         "(github.event_name == 'push' || (github.event_name == 'workflow_dispatch' && inputs.publish))")

    def test_requested_revision_is_built_only_by_hosted_jobs_and_never_by_publication(self) -> None:
        workflows = ROOT / ".github/workflows"
        workflow = yaml.safe_load((workflows / "build-and-test.yml").read_text())
        jobs = workflow["jobs"]
        source = next(step for step in jobs["changes"]["steps"] if step.get("id") == "source")
        self.assertEqual(jobs["changes"]["steps"][0], source)
        # Which branches may publish is decided by the environment, not by the workflow.
        self.assertNotIn("refs/heads/main", (workflows / "build-and-test.yml").read_text())
        self.assertNotIn("refs/heads/main", (workflows / "publish-images.yml").read_text())
        self.assertNotIn("refs/heads/", (workflows / "deploy.yml").read_text())
        self.assertIn("^[0-9a-f]{40}$", source["run"])
        steps = jobs["changes"]["steps"]
        reachable = next(step for step in steps if step.get("name") == "Require the requested commit on a branch of this repository")
        self.assertEqual(steps.index(reachable), 2)
        self.assertEqual(reachable["if"], "steps.source.outputs.candidate == 'true'")
        self.assertEqual(reachable["env"], {"REQUESTED_REVISION": "${{ steps.source.outputs.revision }}"})
        self.assertEqual(reachable["run"], "python3 -B scripts/check-requested-revision.py")
        self.assertIn("inputs.revision", workflow["concurrency"]["group"])
        # A later push must not cancel an earlier push's deployment; pull requests still cancel.
        self.assertEqual(workflow["concurrency"]["group"], "build-and-test-${{ github.event_name }}-"
                         "${{ github.event_name == 'push' && github.sha || github.ref }}"
                         "${{ inputs.revision && format('-{0}', inputs.revision) || '' }}")
        self.assertEqual(workflow["concurrency"]["cancel-in-progress"], "${{ github.event_name == 'pull_request' }}")
        hosted = {"api": "swift-package.yml", "server": "swift-package.yml", "web": "web.yml",
                  "infrastructure": "infrastructure.yml", "dev-stack": "dev-stack.yml",
                  "secret-scan": "secret-scan.yml", "vulnerability-scan": "vulnerability-scan.yml"}
        for name, filename in hosted.items():
            with self.subTest(job=name):
                self.assertEqual(jobs[name]["uses"], "./.github/workflows/" + filename)
                self.assertEqual(jobs[name]["with"]["revision"], "${{ needs.changes.outputs.revision }}")
                called = yaml.safe_load((workflows / filename).read_text())
                for job in called["jobs"].values():
                    self.assertTrue(job["runs-on"].startswith("ubuntu-") or job["runs-on"] == "${{ matrix.runner }}")
                    for runner in job.get("strategy", {}).get("matrix", {}).get("include", []):
                        self.assertTrue(runner["runner"].startswith("ubuntu-"))
                    checkouts = [step for step in job["steps"] if step.get("uses", "").startswith("actions/checkout@")]
                    self.assertEqual([step["with"] for step in checkouts],
                                     [{"ref": "${{ inputs.revision }}", "persist-credentials": False}])
        for name in ("ios", "ios-ui"):
            self.assertEqual(jobs[name]["if"], f"needs.changes.outputs.{name.replace('-', '_')} == 'true'")
        self.assertTrue(" ".join(jobs["api-macos"]["if"].split()).startswith("!inputs.revision && "))
        self.assertTrue(" ".join(jobs["coverage"]["if"].split()).startswith("always() && !inputs.revision && "))
        self.assertEqual(jobs["native-line-coverage"]["needs"], ["ios", "ios-ui"])
        gate = next(step for step in jobs["verification"]["steps"] if step.get("uses", "").startswith("actions/checkout@"))
        # The gate checks out the workflow revision, without a ref and without keeping the token.
        self.assertEqual(gate.get("with"), {"persist-credentials": False})

        stack = yaml.safe_load((workflows / "dev-stack.yml").read_text())["jobs"]["smoke-test"]
        self.assertEqual(stack["env"]["SOURCE_REVISION"], "${{ inputs.revision || github.sha }}")
        tools = next(step for step in stack["steps"] if step.get("name") == "Use the evidence scripts of the workflow revision")
        self.assertIn('git archive "$GITHUB_SHA" scripts/check-vulnerabilities.py scripts/release-artifact.py', tools["run"])
        commands = "\n".join(step.get("run", "") for step in stack["steps"])
        self.assertNotIn("scripts/release-artifact.py package", commands.replace('"$WORKFLOW_SCRIPTS/release-artifact.py" package', ""))

        publication = yaml.safe_load((workflows / "publish-images.yml").read_text())["jobs"]["publish"]
        self.assertEqual(publication["runs-on"], "ubuntu-24.04")
        self.assertEqual(" ".join(publication["if"].split()), "(github.event_name == 'push' || (github.event_name == 'workflow_dispatch' && "
                         "github.event.inputs.publish == 'true')) && vars.TROVE_CANDIDATE_PUBLICATION_ENABLED == 'true'")
        checkouts = [step for step in publication["steps"] if step.get("uses", "").startswith("actions/checkout@")]
        self.assertEqual([step["with"] for step in checkouts], [{"ref": "${{ github.sha }}", "persist-credentials": False}])
        verify = next(step for step in publication["steps"] if "release-artifact.py verify" in step.get("run", ""))
        self.assertEqual(verify["env"]["SOURCE_REVISION"], "${{ inputs.revision || github.sha }}")
        self.assertIn('--revision "$SOURCE_REVISION"', verify["run"])

    def setUp(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/build-and-test.yml").read_text())
        steps = workflow["jobs"]["changes"]["steps"]
        filters = [step for step in steps if step.get("id") == "filter"]
        self.assertEqual(len(filters), 1)
        self.assertEqual(filters[0]["uses"], "dorny/paths-filter@ceb8a2b8f2d89434be7ff52d3de7ec3738c5cc9d")
        self.filters = yaml.safe_load(filters[0]["with"]["filters"])
        self.assertEqual(set(self.filters), SELECTORS)
        # The current rules use only exact paths and directory/**. Reject richer
        # patterns rather than pretending this small ownership check models them.
        for patterns in self.filters.values():
            self.assertIsInstance(patterns, list)
            for pattern in patterns:
                self.assertIsInstance(pattern, str)
                literal = pattern.removesuffix("/**")
                self.assertTrue(literal)
                self.assertFalse(any(character in literal for character in "*?[]{}!()\\"), pattern)

    def selected(self, path: str) -> set[str]:
        return {
            name for name, patterns in self.filters.items()
            if any(path.startswith(pattern[:-2]) if pattern.endswith("/**") else path == pattern
                   for pattern in patterns)
        }

    def test_component_sources_and_shared_api_select_their_consumers(self) -> None:
        cases = {
            "TroveAPI/openapi.yaml": {"api", "participant", "server", "web", "ios", "ios_ui"},
            "TroveAPI/Package.resolved": {"api", "server", "ios", "ios_ui"},
            "TroveAPI/README.md": {"api", "server", "ios", "ios_ui"},
            "TroveAPI/Tests/TroveAPITests/NewTest.swift": {"api", "server", "ios", "ios_ui"},
            "TroveAPI/Sources/TroveAPIServer/Generated/Server.swift": {"api", "server", "ios", "ios_ui"},
            "TroveAPI/Package.swift": {"api", "participant", "server", "ios", "ios_ui"},
            "TroveAPI/openapi-generator-config-client.yaml": {"api", "participant", "server", "ios", "ios_ui"},
            "TroveAPI/Sources/CTroveDeliverySQLite/shim.h": {"api", "participant", "server", "ios", "ios_ui"},
            "TroveAPI/Sources/TroveAPIClient/Generated/Client.swift": {"api", "participant", "server", "ios", "ios_ui"},
            "TroveAPI/Sources/TroveAPITypes/Generated/Types.swift": {"api", "participant", "server", "ios", "ios_ui"},
            "TroveAPI/openapi-generator-config-types.yaml": {"api", "participant", "server", "ios", "ios_ui"},
            "TroveAPI/openapi-generator-config-server.yaml": {"api", "server", "ios", "ios_ui"},
            "TroveParticipant/Package.resolved": {"participant"},
            "TroveParticipant/Sources/TroveParticipant/NewModel.swift": {"participant"},
            "TroveServer/Sources/NewEndpoint.swift": {"server", "ios_ui"},
            "TroveServer/Tests/NewTests.swift": {"server", "ios_ui"},
            "TroveWeb/src/NewView.tsx": {"web"},
            "TroveWeb/package-lock.json": {"web"},
            "TroveiOS/Trove/NewModel.swift": {"ios", "ios_ui"},
            "TroveiOS/TroveTests/NewTests.swift": {"ios", "ios_ui"},
            "TroveInfrastructure/docker/keycloak/participant-realm.json": {"infrastructure", "ios_ui"},
            "TroveInfrastructure/docker/keycloak/researcher-realm.json": {"infrastructure", "ios_ui"},
            "TroveInfrastructure/infrastructure/base/keycloak/theme/login/template.ftl": {"infrastructure", "ios_ui", "web"},
            "TroveInfrastructure/apps/base/server/deployment.yaml": {"infrastructure"},
            "TroveInfrastructure/validator/worker.py": {"server", "infrastructure"},
            "TroveInfrastructure/validator/lifecycle-corpus.json": {"server", "infrastructure"},
            "TroveInfrastructure/validator/manifest.json": {"server", "infrastructure", "ios_ui"},
            "TroveiOS/scripts/verify-synthetic-study-export.py": {"server", "ios", "ios_ui"},
        }
        for path, expected in cases.items():
            with self.subTest(path=path):
                self.assertEqual(self.selected(path), expected)

    def test_root_docker_context_selects_both_image_consumers(self) -> None:
        self.assertEqual(self.selected(".dockerignore"), {"server", "web"})

    def test_image_scanner_setup_selects_both_image_verification_jobs(self) -> None:
        self.assertEqual(self.selected(".github/actions/setup-trivy/action.yml"), {"web", "devstack"})

    def test_web_image_verifier_and_its_environment_select_web(self) -> None:
        for path in ("TroveInfrastructure/tools/verify_web_image.py",
                     "TroveInfrastructure/tools/requirements.txt"):
            with self.subTest(path=path):
                self.assertEqual(self.selected(path), {"web", "infrastructure"})

    def test_recovered_artifact_query_selects_the_postgres_job(self) -> None:
        for path in ("archive_generation.py", "recovery_artifacts.py", "recovery_artifacts.sql", "recovery_inventory.py",
                     "tests/test_recovery_artifact_sql.py"):
            with self.subTest(path=path):
                self.assertEqual(self.selected("TroveInfrastructure/tools/" + path), {"server", "infrastructure"})

    def test_database_operator_client_selects_the_postgres_job(self) -> None:
        for path in ("apps/base/server/configmap.yaml", "database-operator/grant-runtime.sh", "database-operator/grant-runtime.sql",
                     "database-operator/job.yaml", "tools/tests/test_database_operator_transport.py"):
            with self.subTest(path=path):
                self.assertEqual(self.selected("TroveInfrastructure/" + path), {"server", "infrastructure"})

    def test_each_reusable_workflow_selects_its_owner(self) -> None:
        cases = {
            "swift-package": {"api", "server"},
            "web": {"web"},
            "infrastructure": {"infrastructure"},
            "dev-stack": {"devstack"},
            "publish-images": {"devstack"},
            "build-and-test": SELECTORS - {"devstack"},
        }
        for workflow, expected in cases.items():
            with self.subTest(workflow=workflow):
                self.assertEqual(self.selected(f".github/workflows/{workflow}.yml"), expected)

    def test_unrelated_docs_and_similarly_named_directories_do_not_expand_builds(self) -> None:
        for path in ("docs/Architecture.md", "README.md", "TroveAPI-notes/example.swift",
                     "archive/TroveServer/example.swift", "notes/.dockerignore"):
            with self.subTest(path=path):
                self.assertEqual(self.selected(path), set())


if __name__ == "__main__":
    unittest.main()
