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
        documented = set(re.findall(r"^\| `([a-z_]+)` \|", (TERRAFORM / "README.md").read_text(), re.MULTILINE))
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


if __name__ == "__main__":
    unittest.main()
