# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import copy
import json
import os
import re
from pathlib import Path
import sys
import unittest
from unittest.mock import patch
from urllib.parse import quote

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import archive_generation as generation  # noqa: E402
import recovery_inventory as inventory  # noqa: E402
import verify_aws_runtime_plan as runtime  # noqa: E402
from test_recovery_inventory import (ACCOUNT, ARN, BUCKET, REGION, object_entry, marker_entry, upload_entry,  # noqa: E402
                                     version_page, upload_page)


NEW = "12345678-1234-4234-8234-123456789abc"
OTHER = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
POLICY = {"mode": "bounded", "window_days": 14}


def archive_site(value, *, historical=False):
    template = (Path(runtime.__file__).resolve().parents[1] / "terraform/aws-cluster/site-patches.yaml.tftpl").read_text()
    values = {name: "fixture" for name in re.findall(r"\$\{([a-z_]+)\}", template)}
    values.update(recovery_mode="bounded", infrastructure_overlay="aws-dev", apps_overlay="closed",
                  consumers_ready="false", certificate_publisher_suspended="true", archive_generation=value or "",
                  infrastructure_components="[]", apps_components="[]", default_tags="{}",
                  identity_provider_settings="{}", inference_provider_settings="{}", directory_settings="{}",
                  identity_claim='""', team_invitation_domains='""', initial_teams='""',
                  directory_port="636", inference_provider_port="443")
    for key in values:
        if key.endswith("_peers"):
            values[key] = "[]"
    if historical:
        del values["archive_generation"]
    return values

def archive_snapshot(generation_value, *, historical=False):
    site = archive_site(generation_value, historical=historical)
    patches = runtime.canonical_site_patches(site, "bounded")
    root = {"apiVersion": "argoproj.io/v1alpha1", "kind": "Application",
            "metadata": {"name": "root-aws", "namespace": "argocd"}, "spec": {"project": "trove",
                "destination": {"server": "https://kubernetes.default.svc", "namespace": "argocd"}, "source": {
                "repoURL": "https://github.com/SchmiedmayerLab/Trove.git", "path": "TroveInfrastructure/argocd-apps/aws",
                "targetRevision": "a" * 40, "kustomize": {"forceCommonAnnotations": True, "patches": patches}}}}
    return {"terraform_data.site_values": {"values": {"input": site, "output": copy.deepcopy(site)}},
            "kubernetes_manifest.root": {"values": {"manifest": root, "object": copy.deepcopy(root),
                "computed_fields": sorted(runtime.ROOT_ARCHIVE_COMPUTED_FIELDS)}}}


class GenerationGuardTests(unittest.TestCase):
    def plan(self, before=None, after=None):
        return {"variables": {"environment": {"value": "dev"}, "recovery_policy": {"value": POLICY},
                              "archive_generation": {"value": after}, "certificate_serving_ready": {"value": False}},
                "planned_values": {"outputs": {"archive_generation": {"value": after}}},
                "output_changes": {"archive_generation": {"before": before, "after": after, "after_unknown": False}}}

    def test_names_are_deterministic_and_legacy_is_implicit(self):
        self.assertEqual(generation.names(None), {"trove-db": "trove-db", "keycloak-db": "keycloak-db"})
        self.assertEqual(generation.names(NEW), {database: f"{database}-{NEW}" for database in generation.DATABASES})
        for invalid in ("", NEW.upper(), "../archive", 1):
            with self.assertRaises(ValueError):
                generation.names(invalid)
        for environment, policy in (("prod", POLICY), ("dev", {"mode": "disposable", "window_days": None})):
            with self.assertRaises(ValueError):
                generation.validate(NEW, environment, policy)

    def test_ordinary_infrastructure_plan_never_creates_changes_or_clears_authority(self):
        runtime.verify_archive_generation_plan(self.plan())
        runtime.verify_archive_generation_plan(self.plan(NEW, NEW))
        for before, after in ((None, NEW), (NEW, OTHER), (NEW, None)):
            with self.assertRaisesRegex(ValueError, "independently verified retained recovery"):
                runtime.verify_archive_generation_plan(self.plan(before, after))
        plan = self.plan(NEW, NEW)
        plan["output_changes"]["archive_generation"]["after_unknown"] = True
        with self.assertRaises(ValueError):
            runtime.verify_archive_generation_plan(plan)

    def snapshot(self, generation_value, *, historical=False):
        return archive_snapshot(generation_value, historical=historical)

    def test_cluster_requires_persistent_and_existing_root_binding(self):
        plan = self.plan(NEW, NEW)
        prior = self.snapshot(NEW)
        outputs = {"recovery_policy": POLICY, "archive_generation": NEW}
        runtime.verify_cluster_archive_generation(plan, [prior, prior], outputs, "dev")
        plan["variables"]["certificate_serving_ready"]["value"] = True
        runtime.verify_cluster_archive_generation(plan, [prior, prior], outputs, "dev")
        for applied in ({"recovery_policy": POLICY}, outputs | {"archive_generation": OTHER}):
            with self.assertRaisesRegex(ValueError, "requires independently verified retained recovery"):
                runtime.verify_cluster_archive_generation(plan, [prior, prior], applied, "dev")
        runtime.verify_cluster_archive_generation(self.plan(), [{}, {}], {"recovery_policy": POLICY}, "dev")
        legacy = self.snapshot(None)
        historic = self.snapshot(None, historical=True)
        self.assertIn("trove-db-" + NEW, str(prior["kubernetes_manifest.root"]["values"]["manifest"]))
        self.assertNotIn("/spec/plugins/0/parameters/serverName", str(historic))
        legacy_plan = self.plan()
        address = "kubernetes_manifest.root"
        legacy_plan["resource_changes"] = [{"address": address, "change": {"actions": ["update"],
            "before": historic[address]["values"], "after": legacy[address]["values"], "after_unknown": {}}}]
        runtime.verify_cluster_archive_generation(legacy_plan, [legacy, historic], {"recovery_policy": POLICY}, "dev")
        for old in ({}, legacy, self.snapshot(OTHER)):
            with self.assertRaises(ValueError):
                runtime.verify_cluster_archive_generation(plan, [prior, old], outputs, "dev")
        with self.assertRaisesRegex(ValueError, "independently verified retained recovery"):
            runtime.verify_cluster_archive_generation(plan, [prior, prior], {"recovery_policy": POLICY}, "dev")
        with self.assertRaises(ValueError):
            runtime.verify_cluster_archive_generation(self.plan(), [prior, prior], outputs, "dev")
        changed = self.snapshot(OTHER)
        with self.assertRaises(ValueError):
            runtime.verify_cluster_archive_generation(plan, [changed, prior], outputs, "dev")

    def test_effective_root_patches_reject_missing_ambiguous_and_legacy_replacement(self):
        prior = self.snapshot(None, historical=True)
        planned = self.snapshot(None)
        plan = self.plan()
        outputs = {"recovery_policy": POLICY}
        address = "kubernetes_manifest.root"
        plan["resource_changes"] = [{"address": address, "change": {"actions": ["update"],
            "before": prior[address]["values"], "after": planned[address]["values"], "after_unknown": {}}}]
        for index in (0, 1):
            snapshots = [copy.deepcopy(planned), copy.deepcopy(prior)]
            snapshots[index][address]["values"] = {}
            with self.assertRaisesRegex(ValueError, "root archive"):
                runtime.verify_cluster_archive_generation(plan, snapshots, outputs, "dev")
        for field in ("manifest", "object"):
            for malformed in ({}, {"patches": []}):
                changed = copy.deepcopy(planned)
                changed[address]["values"][field]["spec"]["source"]["kustomize"] = malformed
                with self.assertRaises(ValueError):
                    runtime.verify_cluster_archive_generation(plan, [changed, prior], outputs, "dev")
        replacement = copy.deepcopy(prior)
        for field in ("manifest", "object"):
            patch = replacement[address]["values"][field]["spec"]["source"]["kustomize"]["patches"][0]
            patch["patch"] += ('        - target:\n            kind: Cluster\n            name: trove-db\n'
                               '          patch: |\n            - op: add\n'
                               '              path: /spec/plugins/0/parameters/serverName\n'
                               '              value: "trove-db-2"\n')
        with self.assertRaisesRegex(ValueError, "canonical applied archive generation"):
            runtime.verify_cluster_archive_generation(plan, [planned, replacement], outputs, "dev")
        for field in ("manifest", "object"):
            changed = copy.deepcopy(planned)
            patches = changed[address]["values"][field]["spec"]["source"]["kustomize"]["patches"]
            patches.append(copy.deepcopy(patches[0]))
            with self.assertRaisesRegex(ValueError, "canonical applied archive generation"):
                runtime.verify_cluster_archive_generation(plan, [changed, prior], outputs, "dev")
        changed = copy.deepcopy(planned)
        changed[address]["values"]["manifest"]["spec"]["source"]["targetRevision"] = "b" * 40
        with self.assertRaisesRegex(ValueError, "root archive source revision"):
            runtime.verify_cluster_archive_generation(plan, [changed, prior], outputs, "dev")
        changed = copy.deepcopy(planned)
        changed[address]["values"]["manifest"]["spec"]["source"]["kustomize"]["components"] = ["../other"]
        with self.assertRaisesRegex(ValueError, "noncanonical root archive configuration"):
            runtime.verify_cluster_archive_generation(plan, [changed, prior], outputs, "dev")
        plan["resource_changes"] = [{"address": address, "change": {"actions": ["update"],
            "before": prior[address]["values"], "after": planned[address]["values"],
            "after_unknown": {"object": {"spec": {"source": {"kustomize": {"patches": True}}}}}}}]
        with self.assertRaisesRegex(ValueError, "Unknown effective provider"):
            runtime.verify_cluster_archive_generation(plan, [planned, prior], outputs, "dev")

    def test_actual_provider_root_and_drift_cannot_hide_legacy_replacement(self):
        prior, planned = self.snapshot(None, historical=True), self.snapshot(None)
        address = "kubernetes_manifest.root"
        replaced = copy.deepcopy(prior)
        patch = replaced[address]["values"]["object"]["spec"]["source"]["kustomize"]["patches"][0]
        patch["patch"] += '\n        - target:\n            kind: Cluster\n            name: keycloak-db\n          patch: |\n            - op: add\n              path: /spec/plugins/0/parameters/serverName\n              value: "keycloak-db-2"\n'
        plan = self.plan()
        plan["resource_changes"] = [{"address": address, "change": {"actions": ["update"],
            "before": replaced[address]["values"], "after": planned[address]["values"], "after_unknown": {}}}]
        with self.assertRaisesRegex(ValueError, "canonical applied archive generation"):
            runtime.verify_cluster_archive_generation(plan, [planned, replaced], {"recovery_policy": POLICY}, "dev")
        plan["resource_changes"] = [{"address": address, "change": {"actions": ["update"],
            "before": prior[address]["values"], "after": planned[address]["values"], "after_unknown": {}}}]
        plan["resource_drift"] = [{"address": address, "change": {"actions": ["update"],
            "before": replaced[address]["values"], "after": prior[address]["values"]}}]
        with self.assertRaisesRegex(ValueError, "canonical applied archive generation"):
            runtime.verify_cluster_archive_generation(plan, [planned, prior], {"recovery_policy": POLICY}, "dev")

    def test_direct_normal_cluster_plan_checks_effective_root_archive_binding(self):
        prior, planned = self.snapshot(None, historical=True), self.snapshot(None)
        address = "kubernetes_manifest.root"
        outputs = {"account_id": ACCOUNT, "region": REGION, "runtime_enabled": True, "runtime_access_fenced": False,
                   "cluster_name": "trove-dev", "cluster_endpoint": "https://fixture", "recovery_policy": POLICY}
        state = {"version": 4, "lineage": "infra-fixture", "serial": 3,
                 "outputs": {name: {"value": value} for name, value in outputs.items()},
                 "resources": []}
        backend = {"bucket": "trove-dev-tofu-state-" + ACCOUNT, "region": REGION, "key": "aws/terraform.tfstate"}
        binding = {"identity": {"account": ACCOUNT, "region": REGION, "role": f"arn:aws:iam::{ACCOUNT}:role/trove-dev-deployer"},
                   "backend": backend | {"workspace": "default", "key": "aws-cluster/terraform.tfstate"}}
        remote = {"address": "data.terraform_remote_state.infrastructure", "mode": "data", "values": {
            "backend": "s3", "config": backend, "outputs": outputs}}

        def plan_resources(snapshot):
            return [remote] + [resource | {"address": name, "mode": "managed"} for name, resource in snapshot.items()]

        plan = self.plan()
        plan["errored"] = False
        plan["variables"].update({"region": {"value": REGION}, "state_bucket": {"value": backend["bucket"]},
                                  "infrastructure_state_key": {"value": backend["key"]}, "inference_provider": {"value": None}})
        plan["planned_values"] = {"root_module": {"resources": plan_resources(planned)}}
        plan["prior_state"] = {"values": {"root_module": {"resources": plan_resources(prior)}}}
        plan["resource_changes"] = [remote | {"change": {"actions": ["no-op"]}}] + [
            {"address": name, "mode": "managed", "change": {"actions": ["update"], "before": prior[name]["values"],
                                                              "after": planned[name]["values"], "after_unknown": {}}}
            for name in planned]
        with patch.object(runtime, "backend_binding", return_value=backend | {"workspace": "default"}), \
                patch.object(runtime, "command_json", return_value=state), \
                patch.object(runtime, "live_backup_evidence", return_value={}):
            directory = Path(runtime.__file__).resolve().parents[1] / "terraform/aws-cluster"
            runtime.verify_cluster_plan(plan, directory, binding, "dev", teardown=False)
            patch_value = prior[address]["values"]["object"]["spec"]["source"]["kustomize"]["patches"][0]
            patch_value["patch"] += '\n        - target:\n            kind: Cluster\n            name: trove-db\n          patch: |\n            - op: add\n              path: /spec/plugins/0/parameters/serverName\n              value: "trove-db-2"\n'
            with self.assertRaisesRegex(ValueError, "canonical applied archive generation"):
                runtime.verify_cluster_plan(plan, directory, binding, "dev", teardown=False)

    def test_absent_source_kinds_of_the_provider_are_not_populated(self):
        """The Kubernetes provider returns an absent source kind as an object whose members are all null."""
        address = "kubernetes_manifest.root"
        absent = {"helm": {"values": None, "valuesObject": None, "parameters": None, "fileParameters": [], "skipCrds": None,
                           "valueFiles": None, "apiVersions": []},
                  "directory": {"recurse": None, "include": None, "jsonnet": {"libs": None, "tlas": [], "extVars": [{"name": None}]}},
                  "plugin": {"name": None, "env": None, "parameters": None}, "chart": None, "ref": None}
        kustomize = {"components": None, "replicas": [], "images": None, "namespace": None}

        def provided(**changes):
            snapshot = self.snapshot(NEW)
            source = snapshot[address]["values"]["object"]["spec"]["source"]
            source.update(copy.deepcopy(absent) | changes)
            source["kustomize"].update(copy.deepcopy(kustomize))
            return snapshot

        plan, outputs = self.plan(NEW, NEW), {"recovery_policy": POLICY, "archive_generation": NEW}
        runtime.verify_cluster_archive_generation(plan, [provided(), provided()], outputs, "dev")
        jsonnet = absent["directory"]["jsonnet"]
        for change in ({"helm": absent["helm"] | {"skipCrds": False}}, {"helm": absent["helm"] | {"valuesObject": {"a": {"b": ""}}}},
                       {"directory": absent["directory"] | {"jsonnet": jsonnet | {"extVars": [{"name": "x"}]}}},
                       {"plugin": absent["plugin"] | {"env": [{"name": "x"}]}}, {"chart": "traefik"}):
            for snapshots in ([provided(), provided(**change)], [provided(**change), provided()]):
                with self.subTest(change=change), self.assertRaisesRegex(ValueError, "Unknown or noncanonical root archive configuration"):
                    runtime.verify_cluster_archive_generation(plan, snapshots, outputs, "dev")

    def test_new_legacy_root_has_known_manifest_before_provider_creation(self):
        planned = self.snapshot(None)
        address = "kubernetes_manifest.root"
        values = planned[address]["values"]
        values.pop("object")
        plan = self.plan()
        plan["resource_changes"] = [{"address": address, "change": {"actions": ["create"], "before": None,
                                                                     "after": values, "after_unknown": {"object": True}}}]
        runtime.verify_cluster_archive_generation(plan, [planned, {}], {"recovery_policy": POLICY}, "dev")
        plan["resource_changes"][0]["change"]["after_unknown"]["manifest"] = True
        with self.assertRaisesRegex(ValueError, "Unknown configured root"):
            runtime.verify_cluster_archive_generation(plan, [planned, {}], {"recovery_policy": POLICY}, "dev")


class FreshArchiveTests(unittest.TestCase):
    def setUp(self):
        self.prefixes = [f"databases/{name}" for name in generation.names(NEW).values()]
        outputs = {"account_id": ACCOUNT, "region": REGION, "runtime_enabled": False, "runtime_access_fenced": True,
                   "recovery_policy": POLICY, "backup_bucket": BUCKET, "artifact_bucket": "trove-dev-artifacts-fixture",
                   "certificate_secret_arn": f"arn:aws:secretsmanager:{REGION}:{ACCOUNT}:secret:tls-certificate-ABC123"}
        resources = {}
        for address in runtime.PERSISTENT_INSTANCES:
            kind, name = address.split(".", 1)
            instance = {"schema_version": 0, "attributes": {}, "sensitive_attributes": []}
            if "[" in name:
                name, key = name.split("[", 1)
                instance["index_key"] = json.loads(key[:-1])
            resources.setdefault((kind, name), {"mode": "managed", "type": kind, "name": name,
                                                "provider": 'provider["registry.opentofu.org/hashicorp/aws"]',
                                                "instances": []})["instances"].append(instance)
        resources["aws_s3_bucket", "backups"]["instances"][0]["attributes"] = {
            "id": BUCKET, "bucket": BUCKET, "arn": f"arn:aws:s3:::{BUCKET}", "region": REGION}
        self.state = {"version": 4, "lineage": "fixture", "serial": 1, "resources": list(resources.values()),
                      "outputs": {name: {"value": value} for name, value in outputs.items()}}
        self.role = {"account": ACCOUNT, "region": REGION, "role": f"arn:aws:iam::{ACCOUNT}:role/trove-dev-deployer"}
        self.backend = {"workspace": "default", "key": "aws/terraform.tfstate"}
        self.requests = []
        self.collisions = {}
        self.clusters = {"clusters": []}
        self.state_reads = 0
        self.change_state = False
        for context in (patch.dict(os.environ, {}, clear=True),
                        patch.object(inventory, "_target", return_value=inventory._Target("dev", ACCOUNT, REGION, BUCKET)),
                        patch.object(inventory, "_aws", side_effect=self.aws),
                        patch.object(runtime, "operator_binding", return_value={"identity": self.role, "backend": self.backend}),
                        patch.object(runtime, "backend_binding", return_value={"workspace": "default", "key": "aws-cluster/terraform.tfstate"}),
                        patch.object(runtime, "command_json", side_effect=self.state_read),
                        patch.object(runtime, "cluster_state_evidence", return_value={"managed_inventory": [], "state_serial": 4}),
                        patch.object(runtime, "live_fence_evidence", return_value={"backup": "closed"}),
                        patch.object(runtime, "verify_s3_backup_rules"),
                        patch.object(runtime, "absent_bucket_configuration", return_value="ReplicationConfigurationNotFoundError")):
            context.start()
            self.addCleanup(context.stop)

    def state_read(self, command):
        self.state_reads += 1
        self.assertEqual(command[-2:], ["state", "pull"])
        if self.change_state and self.state_reads > 1:
            return self.state | {"serial": 2}
        return self.state

    def aws(self, region, service, operation, request=None):
        self.assertEqual(region, REGION)
        if service == "eks":
            self.assertEqual(operation, "list-clusters")
            return self.clusters
        if service == "sts":
            return {"Account": ACCOUNT, "Arn": ARN}
        self.assertEqual((request["Bucket"], request["ExpectedBucketOwner"]), (BUCKET, ACCOUNT))
        if operation == "get-bucket-location":
            return {"LocationConstraint": REGION}
        if operation == "get-bucket-versioning":
            return {"Status": "Enabled"}
        if operation == "get-bucket-lifecycle-configuration":
            return {"Rules": []}
        prefix = request["Prefix"]
        self.assertIn(prefix, self.prefixes)
        self.requests.append((operation, prefix))
        if operation == "list-object-versions":
            page = version_page(Prefix=quote(prefix, safe=""))
        else:
            self.assertEqual(operation, "list-multipart-uploads")
            page = upload_page(Prefix=quote(prefix, safe=""))
        return page | self.collisions.get((operation, prefix), {})

    def observe(self):
        self.state_reads = 0
        return inventory.fresh_archive_generation("dev", BUCKET, ACCOUNT, NEW)

    def test_fresh_prefixes_rechecked_under_stopped_fence(self):
        result = self.observe()
        self.assertEqual(result["empty_archive_prefixes"], 2)
        self.assertRegex(result["observation_digest"], r"^sha256:[0-9a-f]{64}$")
        self.assertEqual(self.requests, [(operation, prefix) for prefix in self.prefixes
                                         for operation in ("list-object-versions", "list-multipart-uploads")] * 2)
        self.assertEqual(self.state_reads, 2)
        self.assertNotIn(BUCKET, str(result))

    def test_existing_versions_delete_markers_pending_and_truncated_refuse(self):
        prefix = self.prefixes[1]
        for operation, response in (("list-object-versions", {"Versions": [object_entry(prefix, "version")]}),
                                    ("list-object-versions", {"DeleteMarkers": [marker_entry(prefix + "/wal", "marker")]}),
                                    ("list-object-versions", {"Versions": [object_entry(prefix + "/base", "old", latest=False)],
                                                              "DeleteMarkers": [marker_entry(prefix + "/base", "marker")]}),
                                    ("list-multipart-uploads", {"Uploads": [upload_entry(prefix + "/base", "upload")]}),
                                    ("list-object-versions", {"IsTruncated": True}),
                                    ("list-object-versions", {"Prefix": "other"})):
            self.collisions = {(operation, prefix): response}
            with self.subTest(operation=operation, response=response), self.assertRaises(inventory.Refusal):
                self.observe()

    def test_stopped_zero_count_and_empty_for_each_resource_records(self):
        provider = 'provider["registry.opentofu.org/hashicorp/aws"]'
        zero_count = {"mode": "managed", "type": "aws_eks_cluster", "name": "this", "provider": provider, "instances": []}
        empty_for_each = {"mode": "managed", "type": "aws_iam_role", "name": "workload", "provider": provider, "instances": []}
        empty_data = {"mode": "data", "type": "aws_eks_cluster", "name": "this", "provider": provider, "instances": []}
        unchanged = copy.deepcopy(self.state["resources"])
        self.state["resources"] = unchanged + [zero_count, empty_for_each, empty_data]
        self.assertEqual(self.observe()["empty_archive_prefixes"], 2)
        # A resource block with no instances does not satisfy a persistent address.
        self.state["resources"] = copy.deepcopy(unchanged)
        backups = next(item for item in self.state["resources"] if item["type"] == "aws_s3_bucket" and item["name"] == "backups")
        backups["instances"] = []
        with self.assertRaises(inventory.Refusal):
            self.observe()
        # Valid empty blocks may remain in the raw state, but malformed blocks
        # or an actual runtime instance must block the observation.
        for extras in ([zero_count | {"instances": {}}], [zero_count | {"instances": None}],
                       [zero_count | {"mode": "unknown"}], [zero_count | {"type": ""}],
                       [zero_count | {"module": 1}], [zero_count | {"module": "module.replacement[unknown]"}],
                       [zero_count | {"provider": None}],
                       [zero_count, copy.deepcopy(zero_count)],
                       [zero_count | {"instances": [{"index_key": 0, "schema_version": 0,
                                                    "attributes": {"id": "trove-dev"}, "sensitive_attributes": []}]}],
                       [empty_for_each | {"instances": [{"index_key": None, "attributes": {}}]}]):
            self.state["resources"] = copy.deepcopy(unchanged) + extras
            with self.subTest(extras=extras), self.assertRaises(inventory.Refusal):
                self.observe()

    def test_stopped_and_fenced_state_and_eks_absence_required(self):
        original = copy.deepcopy(self.state)
        for field, value in (("runtime_enabled", True), ("runtime_access_fenced", False), ("archive_generation", NEW),
                             ("recovery_policy", {"mode": "disposable", "window_days": None})):
            self.state = copy.deepcopy(original)
            self.state["outputs"][field] = {"value": value}
            with self.assertRaises(inventory.Refusal):
                self.observe()
        self.state = original
        self.clusters = {"clusters": ["trove-dev"]}
        with self.assertRaises(inventory.Refusal):
            self.observe()
        self.assertEqual(self.requests, [])
        self.clusters = {"clusters": []}
        self.change_state = True
        with self.assertRaises(inventory.Refusal):
            self.observe()
        self.change_state = False
        with patch.object(runtime, "live_fence_evidence", side_effect=[{"backup": "closed"}, {"backup": "changed"}]), \
                self.assertRaises(inventory.Refusal):
            self.observe()


class EmptyPeerStateTests(unittest.TestCase):
    def test_zero_instance_blocks_do_not_make_cluster_state_nonempty(self):
        backend = {"bucket": "fixture", "region": "us-west-2", "workspace": "default", "key": "aws/terraform.tfstate"}
        peer = backend | {"key": "aws-cluster/terraform.tfstate"}
        resource = {"module": "module.inference_provider", "mode": "managed", "type": "kubernetes_manifest",
                    "name": "teams", "provider": 'provider["registry.opentofu.org/hashicorp/kubernetes"]', "instances": []}
        state = {"version": 4, "lineage": "fixture", "serial": 7, "resources": [resource]}
        with patch.object(runtime, "command_json", return_value=state):
            self.assertEqual(runtime.cluster_state_evidence(Path("fixture"), backend, peer)["managed_inventory"], [])
            for bad in (resource | {"instances": {}}, resource | {"name": ""},
                        resource | {"instances": [{"index_key": 0, "schema_version": 0, "attributes": {}}]}):
                state["resources"] = [bad]
                with self.assertRaises(ValueError):
                    runtime.cluster_state_evidence(Path("fixture"), backend, peer)


if __name__ == "__main__":
    unittest.main()
