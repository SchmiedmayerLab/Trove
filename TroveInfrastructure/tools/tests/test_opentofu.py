# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Check the contract between the OpenTofu configurations and the deployment steps."""

from pathlib import Path
import re
import unittest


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
        # The server refuses a versioned artifact bucket; only the backup bucket is versioned.
        self.assertEqual(re.findall(r'^resource "aws_s3_bucket_versioning" "[a-z_]+" \{\n\s+bucket = (\S+)', source, re.MULTILINE),
                         ["aws_s3_bucket.backups.id"])
        roles = re.findall(r'^resource "aws_iam_role" "[a-z_]+" \{\n(.*?)^\}', source, re.MULTILINE | re.DOTALL)
        self.assertEqual(len(roles), 5)
        for role in roles:
            self.assertIn("permissions_boundary = local.permissions_boundary", role)
            self.assertRegex(role, r'name\s+= "\$\{local\.name\}-')

    def test_aws_guardrail_tests_exist(self):
        self.assertTrue(list((TERRAFORM / "aws" / "tests").glob("*.tftest.hcl")))
        self.assertTrue(list((TERRAFORM / "aws-cluster" / "tests").glob("*.tftest.hcl")))

    def test_aws_cluster_reads_only_outputs_that_aws_defines(self):
        source = "\n".join(path.read_text() for path in sorted((TERRAFORM / "aws-cluster").glob("*.tf")))
        used = set(re.findall(r"local\.infrastructure\.([a-z_]+)", source))
        self.assertTrue(used)
        self.assertLessEqual(used, outputs(TERRAFORM / "aws"))
        # Only the Argo CD release, the project, the root and the deployment function's Role; no cloud resources.
        self.assertEqual(sorted(re.findall(r'^resource "([a-z0-9_]+)"', source, re.MULTILINE)), [
            "helm_release", "kubernetes_manifest", "kubernetes_manifest", "kubernetes_role_binding_v1",
            "kubernetes_role_v1", "terraform_data", "terraform_data"])


if __name__ == "__main__":
    unittest.main()
