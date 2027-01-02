# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Check the contract between the OpenTofu configurations and the deployment steps."""

from pathlib import Path
import re
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import test_aws_guardrails  # noqa: E402
import verify_aws_runtime_plan  # noqa: E402


ROOT = Path(__file__).resolve().parents[2]
TERRAFORM = ROOT / "terraform"
SHARED_OUTPUTS = {
    "cluster_name",
    "cluster_endpoint",
    "load_balancer_addresses",
    "secret_reader_identity",
    "credentials_command",
}


def configurations():
    return sorted(path for path in TERRAFORM.iterdir() if path.is_dir() and list(path.glob("*.tf")))


def infrastructure_configurations():
    """Configurations that provision a provider's cluster; aws-cluster configures the cluster from aws."""
    return [path for path in configurations() if path.name in ("aws", "gke")]


def outputs(directory):
    return {name for path in directory.glob("*.tf")
            for name in re.findall(r'^output "([a-z0-9_]+)"', path.read_text(), re.MULTILINE)}


class OpenTofuContractTests(unittest.TestCase):
    def test_every_configuration_exposes_the_shared_outputs(self):
        self.assertEqual([path.name for path in configurations()], ["aws", "aws-cluster", "gke"])
        for directory in infrastructure_configurations():
            with self.subTest(configuration=directory.name):
                self.assertLessEqual(SHARED_OUTPUTS, outputs(directory))

    def test_shared_outputs_are_documented(self):
        table = (TERRAFORM / "README.md").read_text().split("| Output | Value |\n", 1)[1].split("\n\n", 1)[0]
        documented = set(re.findall(r"^\| `([a-z_]+)` \|", table, re.MULTILINE))
        self.assertEqual(documented, SHARED_OUTPUTS)

    def test_every_configuration_is_validated_and_has_a_committed_lock(self):
        workflow = (ROOT.parent / ".github/workflows/infrastructure.yml").read_text()
        matrix = re.search(r"tofu-validate:.*?configuration: \[([^\]]+)\]", workflow, re.DOTALL)
        self.assertIsNotNone(matrix)
        validated = [item.strip() for item in matrix.group(1).split(",")]
        # Shared modules are validated and tested too; they have no providers and so no lock.
        modules = sorted(f"modules/{path.name}" for path in (TERRAFORM / "modules").iterdir() if list(path.glob("*.tf")))
        self.assertEqual(validated, [directory.name for directory in configurations()] + modules)
        for directory in configurations():
            with self.subTest(configuration=directory.name):
                self.assertTrue((directory / ".terraform.lock.hcl").is_file())

    def test_aws_and_gke_create_the_same_secret_names(self):
        def names(configuration):
            source = (TERRAFORM / configuration / "secrets.tf").read_text()
            return set(re.findall(r'^    "([a-z-]+)",$', source, re.MULTILINE))

        # Both create the client secret of the identity provider, the inference keyring and the directory password,
        # which only their components read.
        self.assertEqual(len(names("gke")), 10)
        self.assertEqual(names("aws"), names("gke"))

    def test_aws_cleanup_role_names_the_prefixes_of_the_server_keys(self):
        identities = (TERRAFORM / "aws/identities.tf").read_text()
        self.assertIn('artifact_cleanup_list_prefixes   = ["study-export-archives/*", "derived/*"]', identities)
        self.assertIn('artifact_cleanup_delete_prefixes = ["artifacts/", "study-export-archives/", "derived/"]', identities)
        sources = ROOT.parent / "TroveServer/Sources/TroveServer"
        for path, literal in (
            ("Core/ObjectStorage/StoredArtifact.swift", 'var key: String { "artifacts/'),
            ("Modules/FHIR/Exports/StudyExportArchiveStorage.swift", '"study-export-archives/v1/'),
            ("Core/ObjectStorage/DerivedArtifactCache.swift", 'static let root = "derived/"'),
        ):
            with self.subTest(path=path):
                self.assertIn(literal, (sources / path).read_text())

    def test_aws_configuration_avoids_what_the_account_denies_or_cannot_bound(self):
        source = "\n".join(path.read_text() for path in sorted((TERRAFORM / "aws").glob("*.tf")))
        for forbidden in (
            'resource "aws_iam_user"',
            'resource "aws_iam_policy"',
            'resource "aws_route53_zone"',
            'resource "aws_eks_fargate_profile"',
            'resource "aws_lambda_provisioned_concurrency_config"',
            'resource "aws_s3_bucket_object_lock_configuration"',
            'resource "aws_s3_bucket_versioning" "artifacts"',
            'resource "aws_secretsmanager_secret_version"',
            "compute_config",
            "secret_string",
            "SPOT",
        ):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, source)
        # The spend limit owns the deploy function's reserved concurrency; OpenTofu only ignores it.
        self.assertNotRegex(source, r"reserved_concurrent_executions\s*=")
        self.assertIn("ignore_changes = [reserved_concurrent_executions]", source)
        self.assertNotIn('data "aws_lambda_functions"', source)
        self.assertRegex(source, r'check "deploy_function_not_blocked" \{\s+data "aws_lambda_function" "deploy" \{\s+function_name = local\.deploy_function')
        self.assertIn("data.aws_lambda_function.deploy.reserved_concurrent_executions != 0", source)
        # The server refuses a versioned artifact bucket; the backup bucket is versioned.
        self.assertEqual(re.findall(r'^resource "aws_s3_bucket_versioning" "[a-z_]+" \{\n\s+bucket = (\S+)', source, re.MULTILINE),
                         ["aws_s3_bucket.backups.id"])
        roles = re.findall(r'^resource "aws_iam_role" "[a-z_]+" \{\n(.*?)^\}', source, re.MULTILINE | re.DOTALL)
        self.assertEqual(len(roles), 5)
        for role in roles:
            self.assertIn("permissions_boundary = local.permissions_boundary", role)
            if "local.workload_role_names" in role:
                self.assertIn('name = each.key == "certificate-publisher" ? (', role)
                self.assertIn('sha256("${var.certificate_publisher_generation}:${local.oidc_issuer}")', role)
                self.assertIn(') : local.workload_role_names[each.key]', role)
                self.assertRegex(role, r'path\s+= "/"')
            else:
                self.assertRegex(role, r'name\s+= "\$\{local\.name\}-')
        self.assertIn('workload_role_names = { for name in keys(local.workloads) : name => "${local.name}-${name}" }', source)

    def test_aws_persistent_resources_have_destroy_protection(self):
        test_aws_guardrails.verify_guards(TERRAFORM / "aws")

    def test_aws_managed_runtime_resources_are_gated(self):
        root = TERRAFORM / "aws"
        source = "\n".join(path.read_text() for path in sorted(root.glob("*.tf")))
        resources = {f"{kind}.{name}": body for kind, name, body in re.findall(
            r'^resource "([a-z0-9_]+)" "([a-z_]+)" \{\n(.*?)^\}', source, re.MULTILINE | re.DOTALL)}
        self.assertEqual(set(resources), verify_aws_runtime_plan.PERSISTENT_RESOURCES | verify_aws_runtime_plan.RUNTIME_RESOURCES)
        self.assertEqual(test_aws_guardrails.PERSISTENT_RESOURCES, verify_aws_runtime_plan.PERSISTENT_RESOURCES)
        gated_collections = (
            "var.runtime_enabled", "length(local.zones)", "local.session_manager",
            "local.runtime_workloads", "local.workload_policies",
        )
        for address, body in resources.items():
            with self.subTest(resource=address):
                if address in test_aws_guardrails.PERSISTENT_RESOURCES:
                    self.assertNotRegex(body, r"(?m)^\s+enabled\s+=\s+var\.runtime_")
                elif re.search(r"(?m)^  (count|for_each)\s*=", body):
                    self.assertTrue(any(gate in body for gate in gated_collections))
                else:
                    self.assertRegex(body, r"(?m)^    enabled\s+=\s+var\.runtime_enabled")
        self.assertIn("zones    = var.runtime_enabled ?", source)
        self.assertIn('session_manager = var.runtime_enabled && var.api_access == "production" ? 1 : 0', source)
        self.assertIn("runtime_workloads = { for name, workload in local.workloads : name => workload if var.runtime_enabled }", source)
        self.assertIn("workload_policies = var.runtime_enabled ?", source)

    def test_aws_storage_policy_does_not_depend_on_runtime_resources(self):
        # The persistent bucket policies must stay attached without the workload roles.
        storage = (TERRAFORM / "aws/storage.tf").read_text()
        self.assertNotIn("aws_iam_role.", storage)
        self.assertIn('"arn:aws:iam::${local.account_id}:role/${local.workload_role_names[name]}"', storage)

    def test_aws_guardrail_tests_exist(self):
        self.assertTrue(list((TERRAFORM / "aws" / "tests").glob("*.tftest.hcl")))
        self.assertTrue(list((TERRAFORM / "aws-cluster" / "tests").glob("*.tftest.hcl")))

    def test_aws_guardrail_run_overrides_do_not_shadow_shared_mocks(self):
        root = TERRAFORM / "aws/tests"
        guardrails = (root / "guardrails.tftest.hcl").read_text()
        first_run = re.search(r'^run "', guardrails, re.MULTILINE).start()
        shared = set(re.findall(r'^override_(?:data|resource) \{\n  target = (.+)$', guardrails[:first_run], re.MULTILINE))
        for path, text in (("guardrails", guardrails[first_run:]),
                           ("persistent_destroy", (root / "negative/persistent_destroy.tftest.hcl").read_text())):
            local = set(re.findall(r'^  override_(?:data|resource) \{\n    target = (.+)$', text, re.MULTILINE))
            with self.subTest(fixture=path):
                self.assertFalse(shared & local)

    def test_aws_cluster_run_overrides_do_not_shadow_shared_mocks(self):
        intentional = {
            # This negative run replaces the shared test environment with an
            # independently applied bounded dev archive generation, distinct
            # from the requested generation.
            "archive_generation_requires_independently_applied_matching_state": {"data.terraform_remote_state.infrastructure"},
            # This run replaces it with a bounded dev environment that applied
            # the requested generation.
            "matching_archive_generation_opens_consumers_with_its_archive_names": {"data.terraform_remote_state.infrastructure"},
            "stale_root_candidate_refuses_activation": {'data.kubernetes_resource.certificate_candidate["root"]'},
            "stale_publisher_image_refuses_activation": {'data.kubernetes_resource.certificate_candidate["publisher"]'},
            "stale_publisher_service_account_refuses_activation": {'data.kubernetes_resource.certificate_candidate["service_account"]'},
            "stale_non_server_digest_refuses_activation": {'data.kubernetes_resource.certificate_candidate["root"]'},
            # These runs replace the synchronized Applications with those of a held restore, or of one that is not held.
            **dict.fromkeys((
                "a_held_restore_accepts_the_candidate_out_of_sync",
                "a_held_restore_at_another_revision_is_refused",
                "a_held_restore_whose_last_sync_deployed_another_revision_is_refused",
                "a_hold_outside_a_restore_is_refused",
                "an_out_of_sync_root_without_a_hold_is_refused",
                "a_held_root_with_a_synchronizing_child_is_refused",
            ), {f'data.kubernetes_resource.certificate_candidate["{name}"]' for name in ("root", "infrastructure")}),
        }
        for path in (TERRAFORM / "aws-cluster/tests").glob("*.tftest.hcl"):
            text = path.read_text()
            runs = list(re.finditer(r'^run "([^"]+)" \{', text, re.MULTILINE))
            first_run = runs[0].start()
            shared = set(re.findall(r'^override_(?:data|resource) \{\n  target = (.+)$', text[:first_run], re.MULTILINE))
            for index, run in enumerate(runs):
                end = runs[index + 1].start() if index + 1 < len(runs) else len(text)
                local = set(re.findall(r'^  override_(?:data|resource) \{\n    target = (.+)$', text[run.start():end], re.MULTILINE))
                expected = intentional.get(run.group(1), set()) if path.name == "root.tftest.hcl" else set()
                with self.subTest(fixture=path.name, run=run.group(1)):
                    self.assertEqual(shared & local, expected)
                    if path.name == "root.tftest.hcl" and run.group(1) == "archive_generation_requires_independently_applied_matching_state":
                        fixture = text[run.start():end]
                        requested, applied = re.findall(r'archive_generation\s*=\s*"([0-9a-f-]+)"', fixture)
                        self.assertNotEqual(requested, applied)
                        self.assertRegex(fixture, r'recovery_policy\s*=\s*\{ mode = "bounded", window_days = [1-9][0-9]* \}')
                        self.assertRegex(fixture, r'tags\s*=\s*\{ Project = "Trove", Environment = "dev" \}')
                        self.assertIn("expect_failures = [terraform_data.site_values]", fixture)

    def test_aws_guardrail_tests_use_isolated_harness(self):
        workflow = (ROOT.parent / ".github/workflows/infrastructure.yml").read_text()
        self.assertRegex(workflow, r"if: matrix.configuration == 'aws'\n\s+run: python3 -B ../../tools/test_aws_guardrails.py")
        self.assertRegex(workflow, r"if: matrix.configuration != 'aws'\n(?:\s+#.*\n)?\s+run: tofu test")

    def test_aws_guardrail_fixture_overrides_only_the_disposable_copy(self):
        # The new negative fixture may be awaiting staging during local review.
        indexed = test_aws_guardrails.indexed_files() | {test_aws_guardrails.NEGATIVE_FIXTURE}
        with tempfile.TemporaryDirectory() as directory, patch.object(test_aws_guardrails, "indexed_files", return_value=indexed):
            root = Path(directory)
            positive = test_aws_guardrails.prepare_fixture(root / "positive", negative=False)
            negative = test_aws_guardrails.prepare_fixture(root / "negative", negative=True)
            override = (positive / "mock_cleanup_override.tf").read_text()
            self.assertEqual(set(re.findall(r'^resource "([a-z0-9_]+)" "([a-z_]+)"', override, re.MULTILINE)),
                             {tuple(address.split(".")) for address in test_aws_guardrails.PERSISTENT_RESOURCES})
            self.assertEqual(override.count("prevent_destroy = false"), len(test_aws_guardrails.PERSISTENT_RESOURCES))
            test_aws_guardrails.verify_guards(negative)
            test_aws_guardrails.verify_guards(TERRAFORM / "aws")
            self.assertFalse((negative / "mock_cleanup_override.tf").exists())
            guardrails = (positive / "tests/guardrails.tftest.hcl").read_text()
            prefix = guardrails[:re.search(r'^run "', guardrails, re.MULTILINE).start()]
            negative_test = (negative / test_aws_guardrails.NEGATIVE_TEST_FILE).read_text()
            self.assertEqual(negative_test, prefix + (ROOT / test_aws_guardrails.NEGATIVE_FIXTURE).read_text())
            self.assertEqual(re.findall(r'^run "([^"]+)"', negative_test, re.MULTILINE), test_aws_guardrails.NEGATIVE_TEST_RUNS)
            for fixture in (positive, negative):
                self.assertFalse(list(fixture.glob("*.tfvars*")))
                self.assertFalse((fixture / "backend.hcl").exists())
                self.assertFalse(list(fixture.rglob("*.tfstate*")))

    def test_aws_guardrail_fixture_requires_each_indexed_input(self):
        indexed = test_aws_guardrails.indexed_files() | {test_aws_guardrails.NEGATIVE_FIXTURE}
        with tempfile.TemporaryDirectory() as directory:
            destination = Path(directory) / "fixture"
            for missing in sorted(test_aws_guardrails.REQUIRED_INPUTS):
                with self.subTest(missing=missing), patch.object(test_aws_guardrails, "indexed_files", return_value=indexed - {missing}):
                    with self.assertRaisesRegex(RuntimeError, "missing from the Git index"):
                        test_aws_guardrails.prepare_fixture(destination, negative=False)
                    self.assertFalse(destination.exists())

    def test_aws_guardrail_harness_rejects_cleanup_errors_despite_success_summary(self):
        summary = {"type": "test_summary", "test_summary": {"status": "pass", "passed": 1,
                                                              "failed": 0, "errored": 0, "skipped": 0}}
        cleanup = {"type": "test_cleanup", "test_cleanup": {"failed_resources": [{"instance": "aws_s3_bucket.artifacts"}]}}
        error = {"type": "diagnostic", "diagnostic": {"severity": "error", "summary": "Resource instance cannot be destroyed",
                                                    "detail": "Resource instance aws_s3_bucket.artifacts has prevent_destroy set, but the plan calls for it to be destroyed."}}
        unexpected = {"@level": "error", "@message": "Unexpected error"}
        test_aws_guardrails.verify_test_result([summary], 0, 1, negative=False, errored_state=False, stderr_present=False)
        for events, state, stderr in (([summary, cleanup], False, False), ([summary, error], False, False),
                                      ([summary, unexpected], False, False), ([summary], True, False), ([summary], False, True)):
            with self.subTest(events=events, state=state, stderr=stderr), self.assertRaises(RuntimeError):
                test_aws_guardrails.verify_test_result(events, 0, 1, negative=False, errored_state=state, stderr_present=stderr)

    def test_aws_guardrail_harness_requires_protected_destroy_refusal_and_retained_inventory(self):
        summary = {"type": "test_summary", "test_summary": {"status": "pass", "passed": 2,
                                                              "failed": 0, "errored": 0, "skipped": 0}}
        instances = sorted(test_aws_guardrails.PERSISTENT_INSTANCES)
        context = {"@level": "error", "@testfile": test_aws_guardrails.NEGATIVE_TEST_FILE,
                   "@testrun": test_aws_guardrails.NEGATIVE_TEST_RUN}
        cleanup = {**context, "type": "test_cleanup", "@message": test_aws_guardrails.NEGATIVE_CLEANUP_MESSAGE,
                   "test_cleanup": {"failed_resources": [{"instance": name} for name in instances]}}
        errors = [{**context, "type": "diagnostic", "diagnostic": {
            "severity": "error", "summary": "Resource instance cannot be destroyed",
            "detail": f"Resource instance {name} has prevent_destroy set, but the plan calls for it to be destroyed.\n\n"
                      "To proceed, either disable prevent_destroy for this resource or exclude instances of this resource from this round using:\n"
                      f'    -exclude="{name.split("[", 1)[0]}"',
        }} for name in instances]
        warnings = [{**context, "@level": "warn", "type": "diagnostic", "diagnostic": {
            "severity": "warning", "summary": warning,
        }} for warning in ("Resource targeting is in effect", "Applied changes may be incomplete")]
        expected = [summary, cleanup, *errors]
        test_aws_guardrails.verify_test_result(expected, 0, 2, negative=True, errored_state=True, stderr_present=False)
        # OpenTofu may stop walking protected dependencies following a refusal.
        test_aws_guardrails.verify_test_result([summary, cleanup, errors[0]], 0, 2,
                                               negative=True, errored_state=True, stderr_present=False)
        with self.assertRaises(RuntimeError):
            test_aws_guardrails.verify_test_result(expected, 0, 2, negative=True, errored_state=False, stderr_present=False)
        unexpected = [
            {"@level": "error", "@message": "Unexpected untyped error"},
            {"level": "error", "message": "Unexpected error level"},
            {**context, "type": "other", "@message": "Unexpected structured error"},
            {**context, "type": "diagnostic", "diagnostic": {"severity": "error", "summary": "Invalid ARN", "detail": "Invalid ARN"}},
            {**context, "@level": "warn", "type": "diagnostic",
             "diagnostic": {"severity": "warning", "summary": "Unexpected", "detail": "Unexpected"}},
        ]
        incomplete_cleanup = {**cleanup, "test_cleanup": {"failed_resources": [{"instance": name} for name in instances[:-1]]}}
        rejected = [([summary, cleanup], False), (expected + warnings, False), (expected + [errors[0]], False), (expected, True),
                    ([summary, incomplete_cleanup, *errors], False),
                    ([summary, {**cleanup, "@message": "Unexpected cleanup error"}, *errors], False)]
        rejected.extend((expected + [event], False) for event in unexpected)
        for events, stderr in rejected:
            with self.subTest(case=len(events), stderr=stderr), self.assertRaises(RuntimeError):
                test_aws_guardrails.verify_test_result(events, 0, 2, negative=True, errored_state=True, stderr_present=stderr)

    def test_aws_cluster_reads_only_outputs_that_aws_defines(self):
        source = "\n".join(path.read_text() for path in sorted((TERRAFORM / "aws-cluster").glob("*.tf")))
        used = set(re.findall(r"local\.infrastructure\.([a-z_]+)", source))
        self.assertTrue(used)
        self.assertLessEqual(used, outputs(TERRAFORM / "aws"))
        # The Kubernetes configuration also retains the two certificate activation markers.
        self.assertEqual(sorted(re.findall(r'^resource "([a-z0-9_]+)"', source, re.MULTILINE)), [
            "helm_release", "kubernetes_manifest", "kubernetes_manifest", "kubernetes_role_binding_v1",
            "kubernetes_role_v1", "terraform_data", "terraform_data", "terraform_data", "terraform_data"])


if __name__ == "__main__":
    unittest.main()
