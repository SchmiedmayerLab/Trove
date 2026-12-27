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
                  public_access="false", certificate_publisher_suspended="true", archive_generation=value or "",
                  trove_db_recovery_source="", keycloak_db_recovery_source="",
                  infrastructure_components="[]", apps_components="[]", default_tags="{}",
                  identity_provider_settings="{}", inference_provider_settings="{}", directory_settings="{}",
                  identity_claim='""', team_invitation_domains='""', initial_teams='""',
                  directory_port="636", inference_provider_port="443")
    for key in values:
        if key.endswith("_peers"):
            values[key] = "[]"
    if historical:
        for key in runtime.OPTIONAL_SITE_VALUES:
            del values[key]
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
        for invalid in ("", NEW.upper(), "../archive", 1, "00000000-0000-0000-0000-000000000000"):
            with self.assertRaises(ValueError):
                generation.names(invalid)
        disposable = {"mode": "disposable", "window_days": None}
        generation.validate(NEW, POLICY)
        generation.validate(None, disposable)
        for value, policy in ((None, POLICY), (NEW, disposable), (NEW, None), (NEW, POLICY | {"window_days": 0})):
            with self.subTest(value=value, policy=policy), self.assertRaisesRegex(ValueError, "requires a named archive generation"):
                generation.validate(value, policy)

    def test_infrastructure_plan_keeps_or_replaces_the_generation_and_never_removes_it(self):
        # A first setup, an unchanged plan, and a reset or restore from the implicit names or an earlier generation.
        for before, after in ((None, NEW), (NEW, NEW), (NEW, OTHER)):
            runtime.verify_archive_generation_plan(self.plan(before, after))
        for before in (None, NEW):
            with self.assertRaisesRegex(ValueError, "requires a named archive generation"):
                runtime.verify_archive_generation_plan(self.plan(before, None))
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
        runtime.verify_cluster_archive_generation(plan, [prior, prior], outputs)
        plan["variables"]["certificate_serving_ready"]["value"] = True
        runtime.verify_cluster_archive_generation(plan, [prior, prior], outputs)
        for applied in ({"recovery_policy": POLICY}, outputs | {"archive_generation": OTHER}):
            with self.assertRaisesRegex(ValueError, "Apply the descriptor's archive generation to the infrastructure"):
                runtime.verify_cluster_archive_generation(plan, [prior, prior], applied)
        disposable = self.plan()
        disposable["variables"]["recovery_policy"]["value"] = {"mode": "disposable", "window_days": None}
        runtime.verify_cluster_archive_generation(disposable, [{}, {}], {"recovery_policy": disposable["variables"]["recovery_policy"]["value"]})
        with self.assertRaisesRegex(ValueError, "requires a named archive generation"):
            runtime.verify_cluster_archive_generation(self.plan(), [{}, {}], {"recovery_policy": POLICY})
        legacy = self.snapshot(None)
        historic = self.snapshot(None, historical=True)
        self.assertIn("trove-db-" + NEW, str(prior["kubernetes_manifest.root"]["values"]["manifest"]))
        self.assertNotIn("/spec/plugins/0/parameters/serverName", str(historic))
        # A generation or recovery field that the applied values lack renders like an empty one.
        self.assertEqual(historic["kubernetes_manifest.root"], legacy["kubernetes_manifest.root"])
        with self.assertRaises(ValueError):
            runtime.verify_cluster_archive_generation(plan, [prior, {}], outputs)
        with self.assertRaises(ValueError):
            runtime.verify_cluster_archive_generation(plan, [self.snapshot(OTHER), prior], outputs)

    def test_existing_root_moves_to_a_new_generation_in_place(self):
        address = "kubernetes_manifest.root"
        for before, historical in ((None, True), (None, False), (NEW, False)):
            prior, planned = self.snapshot(before, historical=historical), self.snapshot(OTHER)
            prior[address]["values"]["object"]["spec"]["syncPolicy"] = {"automated": {"enabled": False, "prune": True}}
            plan = self.plan(before, OTHER)
            plan["resource_changes"] = [{"address": address, "change": {"actions": ["update"],
                "before": prior[address]["values"], "after": planned[address]["values"], "after_unknown": {}}}]
            outputs = {"recovery_policy": POLICY, "archive_generation": OTHER}
            runtime.verify_cluster_archive_generation(plan, [planned, prior], outputs)
            # A reset turns the automated sync off by removing its policy.
            policy = prior[address]["values"]["object"]["spec"]
            for removed in (None, {"enabled": None, "prune": None, "selfHeal": None}):
                policy["syncPolicy"] = {"automated": removed}
                runtime.verify_cluster_archive_generation(plan, [planned, prior], outputs)
            for running in ({"automated": {}}, {"automated": {"prune": True, "selfHeal": True}}, {"automated": {"enabled": None, "prune": True}},
                            {"automated": {"enabled": True}}, {}, None):
                policy["syncPolicy"] = running
                with self.subTest(before=before, policy=running), self.assertRaisesRegex(ValueError, "while automated sync .* is off"):
                    runtime.verify_cluster_archive_generation(plan, [planned, prior], outputs)
        site = self.snapshot(NEW)["terraform_data.site_values"]["values"]
        with self.assertRaisesRegex(ValueError, "Unknown applied site"):
            generation.require_existing_root(site | {"output": archive_site(OTHER)})

    def test_a_changed_template_updates_a_root_of_the_running_commit(self):
        address, site = "kubernetes_manifest.root", "terraform_data.site_values"
        outputs = {"recovery_policy": POLICY, "archive_generation": NEW}
        committed = (Path(runtime.__file__).resolve().parents[1] / runtime.SITE_TEMPLATE).read_text()
        # The running commit has a patch and a site value that this checkout no longer has.
        running = committed + ("\n- target:\n    kind: Application\n    name: retired\n"
                               "  patch: |\n    value: ${retired_value}\n")
        planned, prior = self.snapshot(NEW), self.snapshot(NEW)
        for field in ("input", "output"):
            prior[site]["values"][field]["retired_value"] = "10.0.0.1/32"
        patches = runtime.canonical_site_patches(prior[site]["values"]["input"], "bounded", running)
        self.assertEqual(len(patches), len(runtime.canonical_site_patches(planned[site]["values"]["input"], "bounded")) + 1)
        for field in ("manifest", "object"):
            prior[address]["values"][field]["spec"]["source"]["kustomize"]["patches"] = copy.deepcopy(patches)
        plan = self.plan(NEW, NEW)
        plan["resource_changes"] = [{"address": address, "change": {"actions": ["update"],
            "before": prior[address]["values"], "after": planned[address]["values"], "after_unknown": {}}}]

        def verify(template, snapshots=(planned, prior)):
            with patch.object(runtime, "_running_site_template", return_value=template):
                runtime.verify_cluster_archive_generation(plan, snapshots, outputs)

        verify(running)
        # Without the running template, or with another one, the root counts as customized.
        for template in (None, committed, running.replace("retired\n", "other\n")):
            with self.subTest(template=template and template[-60:]), self.assertRaisesRegex(ValueError, "root site values|canonical applied"):
                verify(template)
        # The planned root always follows the template of this checkout.
        stale = copy.deepcopy(planned)
        stale[address] = copy.deepcopy(prior[address])
        with self.assertRaisesRegex(ValueError, "canonical applied"):
            verify(running, (stale, prior))
        edited = copy.deepcopy(prior)
        edited[address]["values"]["object"]["spec"]["source"]["kustomize"]["patches"][0]["patch"] += "\n# edited"
        with self.assertRaisesRegex(ValueError, "canonical applied"):
            verify(running, (planned, edited))

    def test_the_running_template_comes_from_the_commit_of_the_live_root(self):
        directory = Path(runtime.__file__).resolve().parents[1]
        head = runtime.subprocess.run(["git", "rev-parse", "HEAD"], cwd=directory, text=True, capture_output=True, check=True).stdout.strip()
        committed = runtime.subprocess.run(["git", "show", f"HEAD:./{runtime.SITE_TEMPLATE}"], cwd=directory, text=True,
                                           capture_output=True, check=True).stdout

        def root(revision):
            return {"object": {"spec": {"source": {"targetRevision": revision}}}}

        self.assertEqual(runtime._running_site_template(root(head)), committed)
        for unknown in (root("f" * 40), root("HEAD"), root(None), {"object": None}, {}):
            with self.subTest(unknown=unknown):
                self.assertIsNone(runtime._running_site_template(unknown))

    def test_both_workloads_check_the_database_generation_exactly_when_it_is_named(self):
        named = runtime.canonical_site_patches(archive_site(NEW), "bounded")
        unnamed = runtime.canonical_site_patches(archive_site(None), "bounded")
        runtime.verify_database_generation(named, NEW)
        runtime.verify_database_generation(unnamed, None)
        self.assertNotIn(runtime.DATABASE_GENERATION, str(unnamed))
        apps = next(index for index, patch in enumerate(named) if patch["target"]["name"] == "apps")

        def changed(old, new, count=-1):
            patches = copy.deepcopy(named)
            self.assertIn(old, patches[apps]["patch"])
            patches[apps]["patch"] = patches[apps]["patch"].replace(old, new, count)
            return patches

        cron = named[apps]["patch"].index("kind: CronJob\n")
        without_cron = copy.deepcopy(named)
        without_cron[apps]["patch"] = named[apps]["patch"][:cron] + named[apps]["patch"][cron:].replace(runtime.DATABASE_GENERATION, "OTHER")
        for patches, value in ((named, OTHER), (named, None), (unnamed, NEW), (without_cron, NEW),
                               (changed("name: trove-server\n", "name: trove-other\n"), NEW),
                               (changed("key: " + runtime.DATABASE_GENERATION, "key: OTHER"), NEW),
                               (changed(f'{runtime.DATABASE_GENERATION}: "{NEW}"', f'OTHER: "{NEW}"'), NEW), ([], NEW)):
            with self.subTest(value=value), self.assertRaises(ValueError):
                runtime.verify_database_generation(patches, value)

    def test_a_recovery_source_requires_its_component_and_another_archive(self):
        restored = archive_site(NEW) | {"trove_db_recovery_source": f"trove-db-{OTHER}",
                                        "infrastructure_components": '["../components/trove-db-recovery"]'}
        self.assertIn(f"trove-db-{OTHER}", str(runtime.canonical_site_patches(restored, "bounded")))
        runtime.canonical_site_patches(restored | {"trove_db_recovery_source": "trove-db"}, "bounded")
        for change in ({"trove_db_recovery_source": ""}, {"infrastructure_components": "[]"},
                       {"trove_db_recovery_source": f"trove-db-{NEW}"}, {"trove_db_recovery_source": f"keycloak-db-{OTHER}"},
                       {"keycloak_db_recovery_source": "keycloak-db"}, {"archive_generation": ""}):
            with self.subTest(change=change), patch.object(runtime.subprocess, "run", side_effect=AssertionError("rendered")), \
                 self.assertRaisesRegex(ValueError, "recovery bootstrap|restored database"):
                runtime.canonical_site_patches(restored | change, "bounded")

    def test_a_failed_offline_rendering_names_its_cause(self):
        with patch.object(runtime.subprocess, "run", side_effect=runtime.subprocess.CalledProcessError(1, "tofu", stderr="Error: template line 7")):
            with self.assertRaisesRegex(ValueError, "offline: Error: template line 7"):
                runtime.canonical_site_patches(archive_site(NEW), "bounded")
        with patch.object(runtime.subprocess, "run", side_effect=runtime.subprocess.TimeoutExpired("tofu", 120)):
            with self.assertRaisesRegex(ValueError, "offline: TimeoutExpired"):
                runtime.canonical_site_patches(archive_site(NEW), "bounded")

    def test_effective_root_patches_reject_missing_ambiguous_and_legacy_replacement(self):
        prior = self.snapshot(None, historical=True)
        planned = self.snapshot(NEW)
        plan = self.plan(None, NEW)
        outputs = {"recovery_policy": POLICY, "archive_generation": NEW}
        address = "kubernetes_manifest.root"
        plan["resource_changes"] = [{"address": address, "change": {"actions": ["update"],
            "before": prior[address]["values"], "after": planned[address]["values"], "after_unknown": {}}}]
        for index in (0, 1):
            snapshots = [copy.deepcopy(planned), copy.deepcopy(prior)]
            snapshots[index][address]["values"] = {}
            with self.assertRaisesRegex(ValueError, "root archive"):
                runtime.verify_cluster_archive_generation(plan, snapshots, outputs)
        for field in ("manifest", "object"):
            for malformed in ({}, {"patches": []}):
                changed = copy.deepcopy(planned)
                changed[address]["values"][field]["spec"]["source"]["kustomize"] = malformed
                with self.assertRaises(ValueError):
                    runtime.verify_cluster_archive_generation(plan, [changed, prior], outputs)
        replacement = copy.deepcopy(prior)
        for field in ("manifest", "object"):
            patch = replacement[address]["values"][field]["spec"]["source"]["kustomize"]["patches"][0]
            patch["patch"] += ('        - target:\n            kind: Cluster\n            name: trove-db\n'
                               '          patch: |\n            - op: add\n'
                               '              path: /spec/plugins/0/parameters/serverName\n'
                               '              value: "trove-db-2"\n')
        with self.assertRaisesRegex(ValueError, "canonical applied archive generation"):
            runtime.verify_cluster_archive_generation(plan, [planned, replacement], outputs)
        for field in ("manifest", "object"):
            changed = copy.deepcopy(planned)
            patches = changed[address]["values"][field]["spec"]["source"]["kustomize"]["patches"]
            patches.append(copy.deepcopy(patches[0]))
            with self.assertRaisesRegex(ValueError, "canonical applied archive generation"):
                runtime.verify_cluster_archive_generation(plan, [changed, prior], outputs)
        changed = copy.deepcopy(planned)
        changed[address]["values"]["manifest"]["spec"]["source"]["targetRevision"] = "b" * 40
        with self.assertRaisesRegex(ValueError, "root archive source revision"):
            runtime.verify_cluster_archive_generation(plan, [changed, prior], outputs)
        changed = copy.deepcopy(planned)
        changed[address]["values"]["manifest"]["spec"]["source"]["kustomize"]["components"] = ["../other"]
        with self.assertRaisesRegex(ValueError, "noncanonical root archive configuration"):
            runtime.verify_cluster_archive_generation(plan, [changed, prior], outputs)
        plan["resource_changes"] = [{"address": address, "change": {"actions": ["update"],
            "before": prior[address]["values"], "after": planned[address]["values"],
            "after_unknown": {"object": {"spec": {"source": {"kustomize": {"patches": True}}}}}}}]
        with self.assertRaisesRegex(ValueError, "Unknown effective provider"):
            runtime.verify_cluster_archive_generation(plan, [planned, prior], outputs)

    def test_actual_provider_root_and_drift_cannot_hide_legacy_replacement(self):
        prior, planned = self.snapshot(None, historical=True), self.snapshot(NEW)
        address = "kubernetes_manifest.root"
        replaced = copy.deepcopy(prior)
        patch = replaced[address]["values"]["object"]["spec"]["source"]["kustomize"]["patches"][0]
        patch["patch"] += '\n        - target:\n            kind: Cluster\n            name: keycloak-db\n          patch: |\n            - op: add\n              path: /spec/plugins/0/parameters/serverName\n              value: "keycloak-db-2"\n'
        plan = self.plan(None, NEW)
        plan["resource_changes"] = [{"address": address, "change": {"actions": ["update"],
            "before": replaced[address]["values"], "after": planned[address]["values"], "after_unknown": {}}}]
        with self.assertRaisesRegex(ValueError, "canonical applied archive generation"):
            runtime.verify_cluster_archive_generation(plan, [planned, replaced], {"recovery_policy": POLICY, "archive_generation": NEW})
        plan["resource_changes"] = [{"address": address, "change": {"actions": ["update"],
            "before": prior[address]["values"], "after": planned[address]["values"], "after_unknown": {}}}]
        plan["resource_drift"] = [{"address": address, "change": {"actions": ["update"],
            "before": replaced[address]["values"], "after": prior[address]["values"]}}]
        with self.assertRaisesRegex(ValueError, "canonical applied archive generation"):
            runtime.verify_cluster_archive_generation(plan, [planned, prior], {"recovery_policy": POLICY, "archive_generation": NEW})

    def test_direct_normal_cluster_plan_checks_effective_root_archive_binding(self):
        prior, planned = self.snapshot(None, historical=True), self.snapshot(NEW)
        address = "kubernetes_manifest.root"
        outputs = {"account_id": ACCOUNT, "region": REGION, "runtime_enabled": True, "runtime_access_fenced": False,
                   "cluster_name": "trove-dev", "cluster_endpoint": "https://fixture", "recovery_policy": POLICY,
                   "archive_generation": NEW}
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

        prior[address]["values"]["object"]["spec"]["syncPolicy"] = {"automated": {"enabled": False}}
        plan = self.plan(None, NEW)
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

    def test_only_the_setup_tool_opens_public_access(self):
        def snapshot(public, trove="", keycloak=""):
            values = archive_site(NEW) | {"public_access": public, "trove_db_recovery_source": trove, "keycloak_db_recovery_source": keycloak,
                                          "apps_overlay": "aws-dev" if public == "true" else "closed"}
            return {"terraform_data.site_values": {"values": {"input": values}}, "kubernetes_manifest.root": {}}

        closed, public = snapshot("false"), snapshot("true")
        for before in (closed, {}):
            with self.assertRaisesRegex(ValueError, "Only the cluster stage"):
                runtime.verify_public_access([public, before], "dev", False)
            runtime.verify_public_access([public, before], "dev", True)
        for planned, before in ((public, public), (closed, closed), ({}, public)):
            runtime.verify_public_access([planned, before], "dev", False)
        # Consumers stop only on request, also those of an internal site.
        internal = copy.deepcopy(closed)
        internal["terraform_data.site_values"]["values"]["input"]["apps_overlay"] = "aws-dev"
        for planned, before in ((closed, public), (internal, public), (closed, internal)):
            for environment, authorized in (("dev", False), ("dev", True), ("tlsrehearsal", False)):
                with self.assertRaisesRegex(ValueError, "stops the consumers of a running site"):
                    runtime.verify_public_access([planned, before], environment, authorized)
                runtime.verify_public_access([planned, before], environment, authorized, closing=True)
        # The TLS rehearsal has no databases to verify.
        runtime.verify_public_access([public, {}], "tlsrehearsal", False)

    def test_a_new_root_restores_both_databases_or_neither(self):
        for sources, valid in ((("a", "b"), True), (("", ""), True), (("a", ""), False), (("", "b"), False)):
            values = archive_site(NEW) | dict(zip(("trove_db_recovery_source", "keycloak_db_recovery_source"), sources))
            planned = {"terraform_data.site_values": {"values": {"input": values}}}
            with self.subTest(sources=sources):
                if valid:
                    runtime.verify_public_access([planned, {}], "dev", False)
                else:
                    with self.assertRaisesRegex(ValueError, "both databases or neither"):
                        runtime.verify_public_access([planned, {}], "dev", True)
                runtime.verify_public_access([planned, planned | {"kubernetes_manifest.root": {}}], "dev", False)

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
        runtime.verify_cluster_archive_generation(plan, [provided(), provided()], outputs)
        jsonnet = absent["directory"]["jsonnet"]
        for change in ({"helm": absent["helm"] | {"skipCrds": False}}, {"helm": absent["helm"] | {"valuesObject": {"a": {"b": ""}}}},
                       {"directory": absent["directory"] | {"jsonnet": jsonnet | {"extVars": [{"name": "x"}]}}},
                       {"plugin": absent["plugin"] | {"env": [{"name": "x"}]}}, {"chart": "traefik"}):
            for snapshots in ([provided(), provided(**change)], [provided(**change), provided()]):
                with self.subTest(change=change), self.assertRaisesRegex(ValueError, "Unknown or noncanonical root archive configuration"):
                    runtime.verify_cluster_archive_generation(plan, snapshots, outputs)

    def test_a_root_of_earlier_recorded_values_is_updated_after_an_interrupted_apply(self):
        """OpenTofu stored the new values and ended before the root, or its patch of the root failed. The states are the same."""
        address, site = "kubernetes_manifest.root", "terraform_data.site_values"
        outputs = {"recovery_policy": POLICY, "archive_generation": OTHER}
        earlier, planned = self.snapshot(NEW), self.snapshot(OTHER)
        root = earlier[address]["values"]
        root["object"]["spec"]["syncPolicy"] = {"automated": None}
        prior = {site: copy.deepcopy(planned[site]), address: earlier[address]}
        plan = self.plan(OTHER, OTHER)
        plan["resource_changes"] = [{"address": address, "change": {"actions": ["update"], "before": root,
                                                                     "after": planned[address]["values"], "after_unknown": {}}}]
        old = earlier[site]["values"]["input"]

        def verify(known, snapshots=(planned, prior)):
            rendered = runtime.rendered_site_values(snapshots, outputs, known)
            runtime.verify_cluster_archive_generation(plan, snapshots, outputs, rendered)
            return rendered

        self.assertEqual(verify([archive_site(None), old, planned[site]["values"]["input"]]), old)
        for known in ([], [archive_site(None)], [old | {"hostname": "other"}], [{}], [{"unknown": "x"}]):
            with self.subTest(known=known), self.assertRaisesRegex(ValueError, "differ from the canonical applied"):
                verify(known)
        # Only the plan that finishes the interrupted change may start from the earlier root.
        changed = copy.deepcopy(planned)
        for field in ("input", "output"):
            changed[site]["values"][field]["hostname"] = "other"
        with self.assertRaisesRegex(ValueError, "differ from the canonical applied"):
            verify([old], (changed, prior))
        # The earlier generation still counts: the root changes it only while its sync is off.
        with patch.dict(root["object"]["spec"], syncPolicy={"automated": {"prune": True}}), \
             self.assertRaisesRegex(ValueError, "while automated sync .* is off"):
            verify([old])

    def test_a_root_that_the_api_already_changed_is_finished(self):
        """OpenTofu was killed after the API had accepted the root and before it stored it: `manifest` is old, `object` is new."""
        address, site = "kubernetes_manifest.root", "terraform_data.site_values"
        outputs = {"recovery_policy": POLICY, "archive_generation": OTHER}
        third = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
        old, new, foreign = self.snapshot(NEW), self.snapshot(OTHER), self.snapshot(third)
        recorded = [old[site]["values"]["input"], foreign[site]["values"]["input"]]

        def verify(manifest, observed, known=recorded, site_values=new, drift=True, change=lambda values: values):
            values = copy.deepcopy(manifest[address]["values"])
            values["object"] = copy.deepcopy(observed[address]["values"]["object"])
            # The new root synchronizes again. Its generation no longer changes.
            values["object"]["spec"]["syncPolicy"] = {"automated": {"prune": True}}
            values = change(values)
            prior = {site: copy.deepcopy(site_values[site]), address: {"values": values}}
            plan = self.plan(OTHER, OTHER)
            plan["resource_changes"] = [{"address": address, "change": {
                "actions": ["update"], "before": values, "after": new[address]["values"], "after_unknown": {}}}]
            if drift:
                plan["resource_drift"] = [{"address": address, "change": {
                    "actions": ["update"], "before": manifest[address]["values"], "after": values}}]
            snapshots = [new, prior]
            rendered = runtime.rendered_site_values(snapshots, outputs, known)
            runtime.verify_cluster_archive_generation(plan, snapshots, outputs, rendered)
            return rendered

        self.assertEqual(verify(old, new), recorded[0])
        self.assertEqual(verify(old, new, drift=False), recorded[0])
        # The state can also hold the earlier site values. Then the saved manifest must be a recorded rendering.
        self.assertEqual(verify(old, new, site_values=old), recorded[0])

        def edited(values):
            values["object"]["spec"]["source"]["kustomize"]["patches"][0]["patch"] += "\n# edited"
            return values

        for name, arguments in {
                "unrecorded manifest": {"manifest": old, "observed": new, "known": recorded[1:]},
                "nothing recorded": {"manifest": old, "observed": new, "known": []},
                "object of another recorded rendering": {"manifest": old, "observed": foreign},
                "new manifest with an old object": {"manifest": new, "observed": old},
                "new manifest with a foreign object": {"manifest": new, "observed": foreign},
                "edited object": {"manifest": old, "observed": new, "change": edited},
                "unrecorded site values not applied": {"manifest": old, "observed": new, "site_values": old, "known": recorded[1:]},
                "site values not applied, foreign object": {"manifest": old, "observed": foreign, "site_values": old},
                "site values not applied, edited object": {"manifest": old, "observed": new, "site_values": old, "change": edited}}.items():
            with self.subTest(name), self.assertRaisesRegex(ValueError, "differ from the canonical applied"):
                verify(**arguments)

    def test_an_interrupted_change_of_public_access_still_needs_its_option(self):
        def snapshot(public):
            return {"terraform_data.site_values": {"values": {"input": {"public_access": public, "apps_overlay": "aws-dev"}}},
                    "kubernetes_manifest.root": {}}

        def rendered(public):
            return snapshot(public)["terraform_data.site_values"]["values"]["input"]

        for target, option, message in (("true", "authorized", "opens public access"), ("false", "closing", "stops the consumers")):
            applied = [snapshot(target), snapshot(target)]
            before = rendered("false" if target == "true" else "true")
            with self.assertRaisesRegex(ValueError, message):
                runtime.verify_public_access(applied, "dev", False, rendered=before)
            runtime.verify_public_access(applied, "dev", **{"authorized": False, option: True}, rendered=before)

    def test_new_root_has_known_manifest_before_provider_creation(self):
        planned = self.snapshot(NEW)
        address = "kubernetes_manifest.root"
        values = planned[address]["values"]
        values.pop("object")
        plan = self.plan(None, NEW)
        plan["resource_changes"] = [{"address": address, "change": {"actions": ["create"], "before": None,
                                                                     "after": values, "after_unknown": {"object": True}}}]
        runtime.verify_cluster_archive_generation(plan, [planned, {}], {"recovery_policy": POLICY, "archive_generation": NEW})
        plan["resource_changes"][0]["change"]["after_unknown"]["manifest"] = True
        with self.assertRaisesRegex(ValueError, "Unknown configured root"):
            runtime.verify_cluster_archive_generation(plan, [planned, {}], {"recovery_policy": POLICY, "archive_generation": NEW})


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

    def test_an_unanswered_read_keeps_its_reason(self):
        for error, message in ((inventory.Unanswered("aws eks list-clusters did not answer in 3 attempts."), "^aws eks list-clusters did not answer"),
                               (inventory.Refusal("AWS list-clusters failed"), "^Could not verify fresh archive targets")):
            with self.subTest(message=message), patch.object(inventory, "_aws", side_effect=error), \
                    self.assertRaisesRegex(inventory.Refusal, message):
                self.observe()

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

    def test_reopening_needs_unused_archives_and_an_empty_cluster_state(self):
        directory = Path(runtime.__file__).resolve().parents[1] / "terraform/aws"
        binding = {"identity": self.role, "backend": self.backend}
        plan = {"variables": {"runtime_enabled": {"value": True}, "runtime_access_fenced": {"value": False}},
                "output_changes": {"runtime_access_fenced": {"before": True, "after": False}},
                "planned_values": {"outputs": {"archive_generation": {"value": NEW}, "recovery_policy": {"value": POLICY}}}}
        outputs = self.state["outputs"]
        outputs["runtime_enabled"]["value"] = True
        outputs.update(vpc_id={"value": "vpc-1"}, load_balancer_allocation_ids={"value": ["eipalloc-1", "eipalloc-2"]})
        free = [{"AllocationId": "eipalloc-2"}, {"AllocationId": "eipalloc-1"}]
        live = {"describe-addresses": {"Addresses": free},
                "describe-load-balancers": {"LoadBalancers": [{"VpcId": "vpc-another-environment"}]}}
        read = lambda command, **_: live[command[6]] if command[0] == "aws" else self.state_read(command)  # noqa: E731
        reads = patch.object(runtime, "command_json", side_effect=read)
        reads.start()
        self.addCleanup(reads.stop)

        def reopen():
            return runtime.runtime_removal_evidence(plan, directory, binding, "dev")

        evidence = reopen()
        self.assertEqual((evidence["empty_archive_generation"], evidence["state_serial"]), (NEW, 1))
        self.assertEqual({prefix for _, prefix in self.requests}, set(self.prefixes))
        # An empty cluster state does not show that the load balancer is gone.
        for operation, response, message in (
                ("describe-addresses", {"Addresses": [free[0], free[1] | {"AssociationId": "eipassoc-1"}]}, "still associated"),
                ("describe-addresses", {"Addresses": [free[0], free[1] | {"NetworkInterfaceId": "eni-1"}]}, "still associated"),
                ("describe-addresses", {"Addresses": free[:1]}, "still associated"),
                ("describe-load-balancers", {"LoadBalancers": [{"VpcId": "vpc-1"}]}, "load balancer remains"),
                ("describe-load-balancers", {"LoadBalancers": [], "NextMarker": "more"}, "load balancer remains")):
            with self.subTest(response=response), patch.dict(live, {operation: response}), \
                    self.assertRaisesRegex(ValueError, message):
                reopen()
        with patch.dict(outputs["vpc_id"], value=None), self.assertRaisesRegex(ValueError, "applied network"):
            reopen()
        # The result of the check before apply differs when the infrastructure or the cluster state changed.
        with patch.dict(self.state, serial=2):
            self.assertNotEqual(reopen(), evidence)
        trove, keycloak = self.prefixes
        for operation, prefix, response in (
                ("list-object-versions", trove, {"Versions": [object_entry(trove + "/wal", "version")]}),
                ("list-object-versions", keycloak, {"DeleteMarkers": [marker_entry(keycloak, "marker")]}),
                ("list-multipart-uploads", keycloak, {"Uploads": [upload_entry(keycloak + "/base", "upload")]})):
            with self.subTest(response=response), patch.object(self, "collisions", {(operation, prefix): response}), \
                    self.assertRaisesRegex(ValueError, "Archive target contains"):
                reopen()
        # The verifier shows only the message of a plain ValueError.
        with patch.object(inventory, "_aws", side_effect=inventory.Unanswered("aws sts get-caller-identity did not answer in 3 attempts.")), \
                self.assertRaisesRegex(ValueError, "^aws sts get-caller-identity did not answer") as unanswered:
            reopen()
        self.assertIs(type(unanswered.exception), ValueError)
        with patch.object(runtime, "cluster_state_evidence", side_effect=ValueError("requires an empty managed cluster state")), \
                self.assertRaisesRegex(ValueError, "empty managed cluster state"):
            reopen()
        for name, value in (("runtime_enabled", False), ("runtime_access_fenced", False)):
            with patch.dict(outputs[name], value=value), self.assertRaisesRegex(ValueError, "applied, fenced runtime"):
                reopen()
        with patch.dict(plan["planned_values"]["outputs"]["archive_generation"], value=None), \
                self.assertRaisesRegex(ValueError, "named archive generation"):
            reopen()
        # Disposable recovery has no archives; every other check stays.
        disposable = {"archive_generation": {"value": None}, "recovery_policy": {"value": {"mode": "disposable", "window_days": None}}}
        with patch.dict(plan["planned_values"], outputs=disposable):
            self.requests.clear()
            self.assertIsNone(reopen()["empty_archive_generation"])
            self.assertEqual(self.requests, [])
            with patch.dict(live, {"describe-load-balancers": {"LoadBalancers": [{"VpcId": "vpc-1"}]}}), \
                    self.assertRaisesRegex(ValueError, "load balancer remains"):
                reopen()
            with patch.dict(outputs["runtime_access_fenced"], value=False), self.assertRaisesRegex(ValueError, "fenced runtime"):
                reopen()
        plan["output_changes"]["runtime_access_fenced"]["before"] = False
        self.assertIsNone(reopen())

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
