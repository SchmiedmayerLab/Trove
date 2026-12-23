# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Exercise the actual marker against local OpenTofu plans and applies."""

import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
MARKER_SOURCE = ROOT / "terraform/aws-cluster/certificate-candidate.tf"
TOFU = shutil.which("tofu")

# Stand-ins for the two live reads use only the built-in local state data source.
# Update both snapshots after saving a plan to prove reads occur during apply.
MODEL = '''
variable "certificate_candidate" { type = any }
variable "certificate_generation" { type = any }
variable "certificate_serving_ready" { type = bool }
variable "ordinary_setting" { type = string }
locals {
  certificate_candidate_required = var.certificate_generation != null && var.certificate_candidate != null
}
resource "terraform_data" "ordinary_setting" {
  input = var.ordinary_setting
}
data "terraform_remote_state" "activation_evidence" {
  for_each = local.certificate_candidate_required ? toset(["registration", "candidate"]) : toset([])
  backend = "local"
  config = { path = "${path.module}/${each.key}.tfstate" }
  depends_on = [terraform_data.certificate_activation, terraform_data.certificate_activation_refresh]
}
output "marker_id" { value = terraform_data.certificate_activation[0].id }
output "observations" {
  value = { for name, read in data.terraform_remote_state.activation_evidence : name => read.outputs.observation }
}
'''


@unittest.skipUnless(TOFU, "local OpenTofu is required")
class CertificateActivationMarkerTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        source = MARKER_SOURCE.read_text()
        marker = re.search(r'^resource "terraform_data" "certificate_activation" \{\n.*?^\}', source, re.MULTILINE | re.DOTALL)
        refresh = re.search(r'^resource "terraform_data" "certificate_activation_refresh" \{\n.*?^\}', source, re.MULTILINE | re.DOTALL)
        self.assertIsNotNone(marker)
        self.assertIsNotNone(refresh)
        self.assertNotRegex(source, r'(?m)^moved\s*\{')
        self.marker = marker.group() + '\n' + refresh.group()
        (self.root / "main.tf").write_text(MODEL + '\n' + self.marker)
        self.tofu("init", "-backend=false", "-input=false")

    def tofu(self, *args):
        result = subprocess.run([TOFU, *args], cwd=self.root, capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def snapshot(self, observation):
        for name in ("registration", "candidate"):
            (self.root / f"{name}.tfstate").write_text(json.dumps({"version": 4, "terraform_version": "1.10.0",
                "serial": 1, "lineage": name, "resources": [],
                "outputs": {"observation": {"value": f"{name}-{observation}", "type": "string"}}}))

    def transition(self, stage, generation, ready, setting, expected_marker_action, expected_refresh_action="update"):
        active = generation is not None
        inputs = {"certificate_candidate": {"revision": "1" * 40} if active else None,
                  "certificate_generation": generation, "certificate_serving_ready": ready, "ordinary_setting": setting}
        (self.root / "stage.tfvars.json").write_text(json.dumps(inputs))
        self.snapshot(f"{stage}-planned")
        self.tofu("plan", "-input=false", "-var-file=stage.tfvars.json", "-out=stage.plan")
        plan = json.loads(self.tofu("show", "-json", "stage.plan"))
        changes = {change["address"]: change for change in plan.get("resource_changes", [])}
        for change in [*changes.values(), *plan.get("resource_drift", [])]:
            self.assertNotIn("delete", change["change"]["actions"], change["address"])
            self.assertNotIn("previous_address", change)
            self.assertNotIn("importing", change["change"])
        marker = changes["terraform_data.certificate_activation[0]"]["change"]
        self.assertEqual(marker["actions"], [expected_marker_action])
        self.assertEqual(marker["after"]["input"], {"candidate": inputs["certificate_candidate"], "generation": generation, "ready": ready})
        unknown_input = marker["after_unknown"].get("input", {})
        self.assertEqual(unknown_input.get("candidate", {}), {})
        self.assertNotIn(True, unknown_input.values())
        self.assertEqual(changes["terraform_data.certificate_activation_refresh"]["change"]["actions"], [expected_refresh_action])
        if active:
            for name in ("registration", "candidate"):
                read = changes[f'data.terraform_remote_state.activation_evidence["{name}"]']
                self.assertEqual(read["change"]["actions"], ["read"])
                self.assertEqual(read["action_reason"], "read_because_dependency_pending")
        self.snapshot(f"{stage}-applied")
        self.tofu("apply", "-input=false", "stage.plan")
        outputs = json.loads(self.tofu("output", "-json"))
        self.assertEqual(outputs["observations"]["value"], {name: f"{name}-{stage}-applied" for name in
                         ("registration", "candidate")} if active else {})
        return outputs["marker_id"]["value"]

    def test_marker_updates_without_deletes_across_activation_transitions(self):
        marker_id = self.transition("closed", None, False, "initial", "create", "create")
        for stage, generation, ready, setting, action in (
            ("issuance", "generation-1", False, "initial", "update"),
            ("ready", "generation-1", True, "initial", "update"),
            ("ordinary", "generation-1", True, "changed", "no-op"),
            ("unchanged", "generation-1", True, "changed", "no-op"),
            ("closed-again", None, False, "changed", "update"),
        ):
            with self.subTest(stage=stage):
                self.assertEqual(self.transition(stage, generation, ready, setting, action), marker_id)


    def test_previous_indexed_marker_updates_without_move_or_recreation(self):
        old_marker = '''
resource "terraform_data" "certificate_activation" {
  count = 1
  triggers_replace = timestamp()
  input = { candidate = var.certificate_candidate, generation = var.certificate_generation, ready = var.certificate_serving_ready }
}
'''
        old_model = MODEL.replace(", terraform_data.certificate_activation_refresh", "")
        (self.root / "main.tf").write_text(old_model + old_marker)
        inputs = {"certificate_candidate": {"revision": "1" * 40}, "certificate_generation": "generation-1",
                  "certificate_serving_ready": False, "ordinary_setting": "initial"}
        (self.root / "stage.tfvars.json").write_text(json.dumps(inputs))
        self.snapshot("old")
        self.tofu("apply", "-input=false", "-auto-approve", "-var-file=stage.tfvars.json")
        old_id = json.loads(self.tofu("output", "-json"))["marker_id"]["value"]
        (self.root / "main.tf").write_text(MODEL + '\n' + self.marker)
        for stage, generation, ready, setting, marker_action, refresh_action in (
            ("issuance", "generation-1", False, "initial", "no-op", "create"),
            ("ready", "generation-1", True, "initial", "update", "update"),
            ("ordinary", "generation-1", True, "changed", "no-op", "update"),
            ("closed", None, False, "changed", "update", "update"),
        ):
            with self.subTest(stage=stage):
                self.assertEqual(self.transition(stage, generation, ready, setting, marker_action, refresh_action), old_id)


if __name__ == "__main__":
    unittest.main()
