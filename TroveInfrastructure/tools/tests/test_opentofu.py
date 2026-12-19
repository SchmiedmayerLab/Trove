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


def outputs(directory):
    return {name for path in directory.glob("*.tf")
            for name in re.findall(r'^output "([a-z0-9_]+)"', path.read_text(), re.MULTILINE)}


class OpenTofuContractTests(unittest.TestCase):
    def test_every_configuration_exposes_the_shared_outputs(self):
        self.assertTrue(configurations())
        for directory in configurations():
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
        self.assertEqual(validated, [directory.name for directory in configurations()])
        for directory in configurations():
            with self.subTest(configuration=directory.name):
                self.assertTrue((directory / ".terraform.lock.hcl").is_file())

    def test_aws_and_gke_create_the_same_secret_names(self):
        def names(configuration):
            source = (TERRAFORM / configuration / "secrets.tf").read_text()
            return set(re.findall(r'^    "([a-z-]+)",$', source, re.MULTILINE))

        self.assertEqual(len(names("aws")), 6)
        self.assertEqual(names("aws"), names("gke"))

    def test_aws_configuration_avoids_what_the_account_denies_or_cannot_bound(self):
        source = "\n".join(path.read_text() for path in sorted((TERRAFORM / "aws").glob("*.tf")))
        for forbidden in (
            'resource "aws_iam_user"',
            'resource "aws_iam_policy"',
            'resource "aws_route53_zone"',
            'resource "aws_eks_fargate_profile"',
            'resource "aws_lambda_provisioned_concurrency_config"',
            'resource "aws_s3_bucket_object_lock_configuration"',
            'resource "aws_s3_bucket_versioning"',
            'resource "aws_secretsmanager_secret_version"',
            "reserved_concurrent_executions",
            "compute_config",
            "secret_string",
            "SPOT",
        ):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, source)
        roles = re.findall(r'^resource "aws_iam_role" "[a-z_]+" \{\n(.*?)^\}', source, re.MULTILINE | re.DOTALL)
        self.assertEqual(len(roles), 4)
        for role in roles:
            self.assertIn("permissions_boundary = local.permissions_boundary", role)
            self.assertRegex(role, r'name\s+= "\$\{local\.name\}-')

    def test_aws_guardrail_tests_exist(self):
        self.assertTrue(list((TERRAFORM / "aws" / "tests").glob("*.tftest.hcl")))


if __name__ == "__main__":
    unittest.main()
