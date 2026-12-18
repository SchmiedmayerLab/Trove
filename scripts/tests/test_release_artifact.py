# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Image handoff boundaries, including incomplete and altered candidates."""

import importlib.util
import io
import json
from pathlib import Path
import tarfile
import os
import tempfile
import unittest
from unittest import mock
from datetime import datetime, timedelta, timezone

import yaml


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("release_artifact", ROOT / "scripts/release-artifact.py")
assert SPEC is not None and SPEC.loader is not None
RELEASE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(RELEASE)
REVISION = "a" * 40
WORKFLOW_REVISION = "e" * 40
IDENTITY = "sha256:" + "b" * 64
VALIDATOR = "sha256:" + "f" * 64


class ReleaseArtifactTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()

    def write(self, path: Path, value: object) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(value))

    def archive(self, path: Path, identity: str = IDENTITY, *, duplicate: bool = False) -> None:
        with tarfile.open(path, "w") as archive:
            data = json.dumps({"schemaVersion": 2, "manifests": [{"digest": identity}]}).encode()
            for _ in range(2 if duplicate else 1):
                member = tarfile.TarInfo("index.json")
                member.size = len(data)
                archive.addfile(member, io.BytesIO(data))

    def scans(self, scan: Path, identity: str = IDENTITY) -> None:
        scan.mkdir(parents=True)
        self.write(scan / "vulnerabilities.json", {"Metadata": {"ImageID": identity}})
        self.write(scan / "sbom.cdx.json", {"bomFormat": "CycloneDX"})
        self.write(scan / "database.json", {"NextUpdate": (datetime.now(timezone.utc) + timedelta(hours=1)).isoformat()})
        self.write(scan / "result.json", {
            "result": "passed", "vulnerabilities": 0, "negativeControlPassed": True, "image": identity,
            "reportSHA256": RELEASE.digest(scan / "vulnerabilities.json"),
            "sbomSHA256": RELEASE.digest(scan / "sbom.cdx.json"),
        })

    def candidate(self, architecture: str = "amd64", component: str = "server") -> Path:
        directory = self.root / architecture / component
        scan = directory / "scan"
        self.scans(scan)
        self.archive(directory / "image.tar")
        artifact = {
            "schemaVersion": 1, "component": component, "architecture": architecture,
            "source": {"revision": REVISION, "clean": True, "treeSHA256": "c" * 64},
            "run": "123", "attempt": "1", "image": IDENTITY,
            "archiveSHA256": RELEASE.digest(directory / "image.tar"),
            "evidence": {name: RELEASE.digest(scan / name) for name in RELEASE.EVIDENCE},
        }
        if component == "validator":
            artifact["validatorIdentity"] = VALIDATOR
        self.write(directory / "artifact.json", artifact)
        return directory

    def candidates(self) -> None:
        for architecture in RELEASE.ARCHITECTURES:
            for component in RELEASE.COMPONENTS:
                self.candidate(architecture, component)

    def verify(self, directory: Path) -> dict[str, object]:
        return RELEASE.verify(directory, "server", "amd64", REVISION, "123", "1")

    def test_all_four_images_and_both_architectures_are_required(self) -> None:
        self.assertEqual(RELEASE.REPOSITORIES, {
            "server": "ghcr.io/schmiedmayerlab/trove-server", "web": "ghcr.io/schmiedmayerlab/trove-web",
            "validator": "ghcr.io/schmiedmayerlab/trove-fhir-validator",
            "authoring": "ghcr.io/schmiedmayerlab/trove-authoring-worker",
        })
        self.candidates()
        result = RELEASE.verify_set(self.root, REVISION, "123", "1")
        self.assertEqual(result, {
            "sourceRevision": REVISION, "run": "123", "attempt": "1", "tag": "sha-" + REVISION + "-123-1",
            "validatorIdentity": VALIDATOR, "repositories": RELEASE.REPOSITORIES,
            "images": {component: {"amd64": IDENTITY, "arm64": IDENTITY} for component in RELEASE.COMPONENTS},
        })
        for architecture in RELEASE.ARCHITECTURES:
            for component in RELEASE.COMPONENTS:
                directory = self.root / architecture / component
                moved = directory.with_name(component + ".missing")
                directory.rename(moved)
                with self.subTest(missing=(architecture, component)), self.assertRaises(ValueError):
                    RELEASE.verify_set(self.root, REVISION, "123", "1")
                moved.rename(directory)
        path = self.root / "arm64/web/artifact.json"
        original = RELEASE.object_file(path)
        self.write(path, {**original, "source": {**original["source"], "treeSHA256": "d" * 64}})
        with self.assertRaises(ValueError):
            RELEASE.verify_set(self.root, REVISION, "123", "1")
        self.write(path, original)
        path = self.root / "arm64/validator/artifact.json"
        original = RELEASE.object_file(path)
        for change in ({"validatorIdentity": "sha256:" + "d" * 64}, {"validatorIdentity": "f" * 64}):
            self.write(path, {**original, **change})
            with self.subTest(change=change), self.assertRaises(ValueError):
                RELEASE.verify_set(self.root, REVISION, "123", "1")
        del original["validatorIdentity"]
        self.write(path, original)
        with self.assertRaises(ValueError):
            RELEASE.verify_set(self.root, REVISION, "123", "1")

    def test_candidate_is_verified_against_the_requested_revision(self) -> None:
        # A manual run builds a requested commit while the workflow runs from another revision.
        self.candidates()
        result = RELEASE.verify_set(self.root, REVISION, "123", "1")
        self.assertEqual(result["sourceRevision"], REVISION)
        self.assertEqual(result["tag"], f"sha-{REVISION}-123-1")
        for revision in (WORKFLOW_REVISION, REVISION[:12], REVISION.upper()):
            with self.subTest(revision=revision), self.assertRaises(ValueError):
                RELEASE.verify_set(self.root, revision, "123", "1")

    def package(self, revision: str, *, head: str = REVISION, clean: bool = True, label: str = REVISION,
                component: str = "validator") -> dict[str, object]:
        source = self.root / "source"
        manifest = source / RELEASE.VALIDATOR_MANIFEST
        manifest.parent.mkdir(parents=True, exist_ok=True)
        manifest.write_text('{"contractRevision": "fixture"}\n')
        scans = self.root / "scans"
        if not scans.exists():
            self.scans(scans)
        output = self.root / "output"
        context = {"revision": head, "clean": clean, "treeSHA256": "c" * 64}

        def docker(*arguments: str, **_: object) -> str:
            if arguments[:3] == ("docker", "image", "inspect"):
                return json.dumps([{"Id": IDENTITY, "Architecture": "amd64", "Os": "linux",
                                    "Config": {"Labels": {"org.opencontainers.image.revision": label}}}])
            if arguments[:3] == ("docker", "image", "save"):
                self.archive(Path(arguments[arguments.index("--output") + 1]))
                return ""
            raise AssertionError(arguments)

        environment = {"GITHUB_ACTIONS": "true", "GITHUB_SHA": WORKFLOW_REVISION, "GITHUB_REPOSITORY": "SchmiedmayerLab/Trove",
                       "GITHUB_RUN_ID": "123", "GITHUB_RUN_ATTEMPT": "1"}
        with mock.patch.dict(os.environ, environment), mock.patch.object(RELEASE, "source_context", return_value=context), \
                mock.patch.object(RELEASE, "command", side_effect=docker):
            RELEASE.package(source, revision, component, "amd64", "trove-fhir-validator:ci", scans, output)
        artifact = RELEASE.object_file(output / "artifact.json")
        for path in output.rglob("*"):
            if path.is_file():
                path.unlink()
        for path in sorted(output.rglob("*"), reverse=True):
            path.rmdir()
        output.rmdir()
        return artifact

    def test_package_records_the_requested_revision_and_validator_identity(self) -> None:
        artifact = self.package(REVISION)
        self.assertEqual(artifact["source"]["revision"], REVISION)
        self.assertEqual(artifact["run"], "123")
        manifest = self.root / "source" / RELEASE.VALIDATOR_MANIFEST
        self.assertEqual(artifact["validatorIdentity"], "sha256:" + RELEASE.digest(manifest))
        self.assertNotIn("validatorIdentity", self.package(REVISION, component="server"))
        for arguments in ({"revision": WORKFLOW_REVISION}, {"revision": REVISION, "head": WORKFLOW_REVISION},
                          {"revision": REVISION, "clean": False}, {"revision": REVISION, "label": WORKFLOW_REVISION}):
            with self.subTest(arguments=arguments), self.assertRaises(ValueError):
                self.package(**arguments)

    def test_registry_preserves_runtime_and_attestation_descriptors(self) -> None:
        plan = self.root / "plan.json"
        verified = {"sourceRevision": REVISION, "run": "123", "attempt": "1", "tag": f"sha-{REVISION}-123-1",
                    "validatorIdentity": VALIDATOR, "images": {
                        component: {architecture: IDENTITY for architecture in RELEASE.ARCHITECTURES}
                        for component in RELEASE.COMPONENTS}}
        self.write(plan, verified)
        for component in RELEASE.COMPONENTS:
            combined = []
            for architecture in RELEASE.ARCHITECTURES:
                descriptors = [
                    {"digest": "sha256:" + "c" * 64, "size": 100,
                     "platform": {"os": "linux", "architecture": architecture}},
                    {"digest": "sha256:" + "d" * 64, "size": 100,
                     "platform": {"os": "unknown", "architecture": "unknown"},
                     "annotations": {"vnd.docker.reference.type": "attestation-manifest",
                                     "vnd.docker.reference.digest": "sha256:" + "c" * 64}},
                ]
                self.write(self.root / f"{component}-{architecture}.json",
                           {"digest": IDENTITY, "manifests": descriptors})
                combined.extend(descriptors)
            self.write(self.root / f"{component}.json", {"digest": IDENTITY, "manifests": combined})
        evidence = RELEASE.registry_result(plan, self.root)
        self.assertEqual(evidence, {
            "schemaVersion": 1, "sourceRevision": REVISION, "run": "123", "attempt": "1",
            "tag": f"sha-{REVISION}-123-1", "validatorIdentity": VALIDATOR,
            "images": {component: {"repository": RELEASE.REPOSITORIES[component], "digest": IDENTITY,
                                   "platforms": {"amd64": IDENTITY, "arm64": IDENTITY}}
                       for component in RELEASE.COMPONENTS},
        })
        for change in ({"tag": f"sha-{REVISION}-123-2"}, {"run": 123}, {"attempt": "x"}, {"validatorIdentity": None},
                       {"images": {key: value for key, value in verified["images"].items() if key != "authoring"}}):
            self.write(plan, {**verified, **change})
            with self.subTest(change=change), self.assertRaises(ValueError):
                RELEASE.registry_result(plan, self.root)
        self.write(plan, verified)
        path = self.root / "web.json"
        original = RELEASE.object_file(path)
        for descriptors in ([], original["manifests"][:-1], [*original["manifests"], {}]):
            self.write(path, {**original, "manifests": descriptors})
            with self.subTest(descriptors=descriptors), self.assertRaises(ValueError):
                RELEASE.registry_result(plan, self.root)
        self.write(path, original)
        path = self.root / "web-arm64.json"
        original = RELEASE.object_file(path)
        for change in ({"digest": "sha256:" + "e" * 64}, {"manifests": [None]},
                       {"manifests": original["manifests"][:1]}):
            self.write(path, {**original, **change})
            with self.subTest(change=change), self.assertRaises(ValueError):
                RELEASE.registry_result(plan, self.root)

    def test_altered_source_run_component_architecture_and_status_fail(self) -> None:
        directory = self.candidate()
        original = RELEASE.object_file(directory / "artifact.json")
        changes = {"schemaVersion": [True, 2], "component": ["web"], "architecture": ["arm64"],
                   "run": ["124", 123], "attempt": ["2"], "image": ["invalid"], "evidence": [{}],
                   "source": [{"revision": REVISION, "clean": False, "treeSHA256": "c" * 64},
                              {"revision": "d" * 40, "clean": True, "treeSHA256": "c" * 64}]}
        for key, values in changes.items():
            for value in values:
                self.write(directory / "artifact.json", {**original, key: value})
                with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                    self.verify(directory)
        self.write(directory / "artifact.json", original)
        self.verify(directory)

    def test_changed_archive_and_evidence_bytes_fail(self) -> None:
        directory = self.candidate()
        for path in [directory / "image.tar", *(directory / "scan" / name for name in RELEASE.EVIDENCE)]:
            before = path.read_bytes()
            path.write_bytes(before + b" ")
            with self.subTest(path=path.name), self.assertRaises(ValueError):
                self.verify(directory)
            path.write_bytes(before)

    def test_duplicate_or_wrong_archive_identity_fails(self) -> None:
        archive = self.root / "image.tar"
        self.archive(archive, duplicate=True)
        with self.assertRaises(ValueError):
            RELEASE.archive_identity(archive, IDENTITY)
        self.archive(archive, "sha256:" + "d" * 64)
        with self.assertRaises(ValueError):
            RELEASE.archive_identity(archive, IDENTITY)

    def test_symlinked_evidence_is_not_followed(self) -> None:
        external = self.root / "outside.json"
        self.write(external, {})
        link = self.root / "linked.json"
        link.symlink_to(external)
        for function in (RELEASE.object_file, RELEASE.digest):
            with self.assertRaises(ValueError):
                function(link)

    def test_failed_scan_missing_control_and_expired_database_fail(self) -> None:
        directory = self.candidate() / "scan"
        original = RELEASE.object_file(directory / "result.json")
        for change in ({"result": "failed"}, {"negativeControlPassed": False}, {"vulnerabilities": True},
                       {"vulnerabilities": 1}, {"image": "sha256:" + "d" * 64}):
            self.write(directory / "result.json", {**original, **change})
            with self.subTest(change=change), self.assertRaises(ValueError):
                RELEASE.scan_identity(directory, IDENTITY)
        self.write(directory / "result.json", original)
        self.write(directory / "database.json", {"NextUpdate": "2000-01-01T00:00:00Z"})
        with self.assertRaises(ValueError):
            RELEASE.scan_identity(directory, IDENTITY, fresh=True)

    def test_review_and_protected_branches_are_required(self) -> None:
        path = self.root / "environment.json"
        environment = {"name": "image-publication", "deployment_branch_policy": {"protected_branches": True},
                       "protection_rules": [{"type": "required_reviewers", "prevent_self_review": True,
                                             "reviewers": [{"type": "User", "reviewer": {"login": "reviewer"}}]}]}
        self.write(path, environment)
        RELEASE.approval_environment(path)
        self.write(path, {**environment, "protection_rules": [{"type": "required_reviewers", "prevent_self_review": False,
                                                               "reviewers": [{"type": "Team", "reviewer": {"slug": "maintainers"}}]}]})
        RELEASE.approval_environment(path)
        # The environment may admit selected branches instead of protected branches, if it names them.
        self.write(path, {**environment, "deployment_branch_policy": {"protected_branches": False,
                                                                      "custom_branch_policies": True}})
        policies = self.root / "policies.json"
        for patterns in ([{"name": "main", "type": "branch"}],
                         [{"name": "main", "type": "branch"}, {"name": "deployment/*", "type": "branch"}]):
            self.write(policies, patterns)
            RELEASE.approval_environment(path, policies)
        with self.assertRaises(ValueError):
            RELEASE.approval_environment(path)
        for patterns in ([], [{"name": "*", "type": "branch"}], [{"name": "main", "type": "branch"}, {"name": "**"}],
                         [{"name": "*/*", "type": "branch"}], [{"name": "", "type": "branch"}],
                         [{"name": "main", "type": "other"}], [{"name": None, "type": "branch"}], [None], {}):
            self.write(policies, patterns)
            with self.subTest(patterns=patterns), self.assertRaises(ValueError):
                RELEASE.approval_environment(path, policies)
        self.write(path, environment)
        self.write(policies, [{"name": "*", "type": "branch"}])
        RELEASE.approval_environment(path, policies)
        for reviewer in ({"type": "User", "reviewer": {"id": 1}}, {"type": "Team", "reviewer": {"id": 2, "slug": ""}}):
            self.write(path, {**environment, "protection_rules": [{"type": "required_reviewers", "reviewers": [reviewer]}]})
            RELEASE.approval_environment(path)
        unidentified = ({"type": "User", "reviewer": {}}, {"type": "User", "reviewer": {"login": ""}},
                        {"type": "User", "reviewer": {"login": " "}}, {"type": "User", "reviewer": {"slug": "maintainers"}},
                        {"type": "Team", "reviewer": {"login": "reviewer"}}, {"type": "Team", "reviewer": {"slug": None}},
                        {"type": "User", "reviewer": {"id": "1"}}, {"type": "User", "reviewer": {"id": True}},
                        {"type": "User", "reviewer": {"id": 1.0}})
        for reviewer in unidentified:
            self.write(path, {**environment, "protection_rules": [{"type": "required_reviewers", "reviewers": [
                {"type": "User", "reviewer": {"login": "reviewer"}}, reviewer]}]})
            with self.assertRaises(ValueError):
                RELEASE.approval_environment(path)
        for change in ({"name": "other"}, {"protection_rules": []}, {"deployment_branch_policy": None},
                       {"protection_rules": [{"type": "required_reviewers", "prevent_self_review": False, "reviewers": []}]},
                       {"protection_rules": [{"type": "required_reviewers"}]},
                       {"protection_rules": [{"type": "required_reviewers", "reviewers": None}]},
                       {"protection_rules": [{"type": "required_reviewers", "reviewers": [{}]}]},
                       {"protection_rules": [{"type": "required_reviewers", "reviewers": [None]}]},
                       {"protection_rules": [{"type": "required_reviewers", "reviewers": [{"type": "User"}]}]},
                       {"protection_rules": [{"type": "branch_policy", "reviewers": [{"type": "User"}]}]},
                       {"deployment_branch_policy": {"protected_branches": False, "custom_branch_policies": False}},
                       {"deployment_branch_policy": {}}, {"deployment_branch_policy": []},
                       {"deployment_branch_policy": {"protected_branches": "true", "custom_branch_policies": 1}}):
            self.write(path, {**environment, **change})
            with self.assertRaises(ValueError):
                RELEASE.approval_environment(path)

    def test_publication_consumes_both_tested_architectures_without_build_or_deployment(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/publish-images.yml").read_text())
        job = workflow["jobs"]["publish"]
        self.assertIn("vars.TROVE_CANDIDATE_PUBLICATION_ENABLED == 'true'", job["if"])
        self.assertEqual(job["environment"], "image-publication")
        commands = "\n".join(step.get("run", "") for step in job["steps"])
        self.assertIn("environments/image-publication", commands)
        self.assertIn("environments/image-publication/deployment-branch-policies", commands)
        # A later deployment downloads the evidence by artifact ID.
        evidence = next(step for step in job["steps"] if step.get("id") == "evidence")
        self.assertEqual(evidence["with"]["name"], "Trove-Published-Candidate")
        self.assertEqual(job["outputs"], {"evidence-artifact-id": "${{ steps.evidence.outputs.artifact-id }}"})
        self.assertEqual(workflow[True]["workflow_call"]["outputs"]["evidence-artifact-id"]["value"],
                         "${{ jobs.publish.outputs.evidence-artifact-id }}")
        self.assertIn('--environment "$environment" "${policies[@]}"', commands)
        self.assertIn(".repositories[$c]", commands)
        self.assertNotIn("docker build ", commands)
        self.assertNotIn("buildx build", commands)
        self.assertNotIn("kubectl", commands)
        self.assertIn("docker image load", commands)
        self.assertIn("docker image push", commands)
        self.assertLess(commands.index("release-artifact.py verify"), commands.index("docker image push"))
        # The candidate job runs the requested commit's code, so the loaded bytes are scanned again before the push.
        self.assertIn("./.github/actions/setup-trivy", [step.get("uses") for step in job["steps"]])
        self.assertLess(commands.index("release-artifact.py verify"), commands.index("scripts/check-vulnerabilities.py image"))
        self.assertLess(commands.index("scripts/check-vulnerabilities.py image"), commands.index("docker image push"))
        artifacts = [step["with"]["name"] for step in job["steps"] if step.get("uses", "").startswith("actions/download-artifact@")]
        self.assertEqual(set(artifacts), {"Trove-Candidates-amd64", "Trove-Candidates-arm64"})
        stack = yaml.safe_load((ROOT / ".github/workflows/dev-stack.yml").read_text())["jobs"]["smoke-test"]
        self.assertEqual({entry["architecture"] for entry in stack["strategy"]["matrix"]["include"]}, {"amd64", "arm64"})
        commands = "\n".join(step.get("run", "") for step in stack["steps"])
        self.assertLess(commands.index("npm run test:e2e"), commands.index('"$WORKFLOW_SCRIPTS/release-artifact.py" package'))
        self.assertIn("--provenance=mode=max --sbom=true", commands)
        package = next(step["run"] for step in stack["steps"] if '"$WORKFLOW_SCRIPTS/release-artifact.py" package' in step.get("run", ""))
        self.assertIn("for component in server web validator authoring; do", package)
        self.assertIn('--revision "$SOURCE_REVISION"', package)
        # Every published image carries its source commit, which packaging compares with the checkout.
        validator = next(step["run"] for step in stack["steps"] if "-t trove-fhir-validator:ci" in step.get("run", ""))
        self.assertIn('--label "org.opencontainers.image.revision=$SOURCE_REVISION"', validator)
        check = (ROOT / "scripts/check").read_text()
        self.assertIn('--label "org.opencontainers.image.revision=$SOURCE_REVISION"', check)
        authoring = next(step for step in stack["steps"] if "scripts/check authoring-worker" in step.get("run", ""))
        self.assertNotIn("env", authoring)
        self.assertIn("SOURCE_REVISION", stack["env"])


if __name__ == "__main__":
    unittest.main()
