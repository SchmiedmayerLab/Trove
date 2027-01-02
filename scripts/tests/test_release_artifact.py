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
import subprocess
import sys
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
SOURCE = {"revision": REVISION, "clean": True, "treeSHA256": "c" * 64}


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
            "source": SOURCE,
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
            "sourceRevision": REVISION, "source": SOURCE, "run": "123", "attempt": "1", "tag": "sha-" + REVISION + "-123-1",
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

    def test_extension_component_preflight_returns_verified_identity(self) -> None:
        directory = self.candidate(component="timescaledb-oss")
        output = self.root / "verified.json"
        result = subprocess.run([
            sys.executable, "-B", str(ROOT / "scripts/release-artifact.py"), "verify-component",
            "--artifact", str(directory), "--component", "timescaledb-oss", "--architecture", "amd64",
            "--revision", REVISION, "--run", "123", "--attempt", "1", "--output", str(output),
        ], check=False, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(RELEASE.object_file(output), RELEASE.object_file(directory / "artifact.json"))

    def assert_kind_preflight_rejects(self, directory: Path, revision: str, run: str, attempt: str,
                                     diagnostic: str, *, accept_test_chart: bool = False, **overrides: str) -> None:
        marker = self.root / "operation"
        stubs = self.root / "stubs"
        stubs.mkdir(exist_ok=True)
        for tool in ("docker", "kind", "kubectl", "helm"):
            stub = stubs / tool
            stub.write_text('#!/bin/sh\nprintf "%s\\n" "$0" >> "$PROBE_MARKER"\nexit 99\n')
            stub.chmod(0o755)
        uname = stubs / "uname"
        uname.write_text('#!/bin/sh\ncase "$1" in -s) echo Linux;; -m) echo x86_64;; *) exit 2;; esac\n')
        uname.chmod(0o755)
        chart = self.root / "synthetic-chart"
        chart.write_text("synthetic chart bytes")
        if accept_test_chart:
            # Supply only the pinned chart hash. The OCI archive is checked by the real verifier.
            checksum = stubs / "shasum"
            checksum.write_text(
                '#!/bin/sh\nprintf "%s  %s\\n" b53d3991fe84bcf38767e7702cae78666265427a127a26fff168ab4207d2b1df "$3"\n'
            )
            checksum.chmod(0o755)
        environment = {key: value for key, value in os.environ.items()
                       if key not in ("DOCKER_HOST", "DOCKER_CONTEXT") and not key.startswith("HELM_KUBE")}
        environment.update(PATH=f"{stubs}{os.pathsep}{os.environ['PATH']}", PROBE_MARKER=str(marker),
                           RUNNER_TEMP=str(self.root), **overrides)
        result = subprocess.run([
            "bash", str(ROOT / "TroveInfrastructure/timescaledb-extension/verify-kind.sh"),
            "amd64", str(chart), str(directory), revision, run, attempt,
        ], check=False, capture_output=True, text=True, env=environment, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(marker.exists(), "Docker, kind, Kubectl or Helm ran before preflight rejected the input.")
        self.assertIn(diagnostic, result.stderr)
        self.assertFalse((directory / "runtime-proof.json").exists())

    def test_kind_rejects_intact_artifact_from_another_revision_run_or_attempt(self) -> None:
        directory = self.candidate(component="timescaledb-oss")
        for identity in (("d" * 40, "123", "1"), (REVISION, "124", "1"), (REVISION, "123", "2")):
            with self.subTest(identity=identity):
                self.assert_kind_preflight_rejects(directory, *identity, "Candidate artifact verification failed.")

    def test_kind_rejects_expired_scan_even_with_intact_archive(self) -> None:
        directory = self.candidate(component="timescaledb-oss")
        database = directory / "scan/database.json"
        self.write(database, {"NextUpdate": (datetime.now(timezone.utc) - timedelta(hours=1)).isoformat()})
        artifact = RELEASE.object_file(directory / "artifact.json")
        artifact["evidence"]["database.json"] = RELEASE.digest(database)
        self.write(directory / "artifact.json", artifact)
        self.assert_kind_preflight_rejects(directory, REVISION, "123", "1", "Candidate artifact verification failed.")

    def test_kind_rejects_invalid_chart_before_any_operation(self) -> None:
        directory = self.candidate(component="timescaledb-oss")
        self.assert_kind_preflight_rejects(directory, REVISION, "123", "1", "CNPG chart checksum verification failed.")

    def test_kind_rejects_malformed_oci_before_any_operation(self) -> None:
        directory = self.candidate(component="timescaledb-oss")
        # The artifact envelope is valid, but image.tar lacks the OCI layout.
        self.assert_kind_preflight_rejects(directory, REVISION, "123", "1",
                                           "Cannot prepare named OCI archive: 'oci-layout'", accept_test_chart=True)

    def test_kind_rejects_ambient_helm_endpoint_and_credentials_before_any_operation(self) -> None:
        directory = self.candidate(component="timescaledb-oss")
        for name, value in {
            "HELM_KUBEAPISERVER": "https://other-cluster.invalid",
            "HELM_KUBECONTEXT": "other-cluster",
            "HELM_KUBETOKEN": "synthetic-test-token",
            "HELM_KUBECAFILE": "/synthetic/other-ca",
            "HELM_KUBEASUSER": "synthetic-user",
            "HELM_KUBEASGROUPS": "synthetic-group",
            "HELM_KUBEINSECURE_SKIP_TLS_VERIFY": "true",
            "HELM_KUBETLS_SERVER_NAME": "other-cluster.invalid",
        }.items():
            with self.subTest(name=name):
                self.assert_kind_preflight_rejects(directory, REVISION, "123", "1",
                                                   f"Unexpected Helm Kubernetes override: {name}", **{name: value})

    def test_extension_set_requires_both_architectures_from_one_source(self) -> None:
        self.candidate(component="timescaledb-oss")
        with self.assertRaises(ValueError):
            RELEASE.verify_set(self.root, REVISION, "123", "1", ("timescaledb-oss",))
        self.candidate("arm64", "timescaledb-oss")
        result = RELEASE.verify_set(self.root, REVISION, "123", "1", ("timescaledb-oss",))
        self.assertEqual(result, {
            "sourceRevision": REVISION, "source": SOURCE, "run": "123", "attempt": "1", "tag": f"sha-{REVISION}-123-1",
            "repositories": {"timescaledb-oss": "ghcr.io/schmiedmayerlab/trove-timescaledb-oss"},
            "images": {"timescaledb-oss": {"amd64": IDENTITY, "arm64": IDENTITY}},
        })
        # The extension is never part of the application image set.
        with self.assertRaises(ValueError):
            RELEASE.verify_set(self.root, REVISION, "123", "1")
        path = self.root / "arm64/timescaledb-oss/artifact.json"
        altered = RELEASE.object_file(path)
        altered["source"]["treeSHA256"] = "d" * 64
        self.write(path, altered)
        with self.assertRaises(ValueError):
            RELEASE.verify_set(self.root, REVISION, "123", "1", ("timescaledb-oss",))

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
        verified = {"sourceRevision": REVISION, "source": SOURCE, "run": "123", "attempt": "1", "tag": f"sha-{REVISION}-123-1",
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
            "schemaVersion": 1, "sourceRevision": REVISION, "source": SOURCE, "run": "123", "attempt": "1",
            "tag": f"sha-{REVISION}-123-1", "validatorIdentity": VALIDATOR,
            "images": {component: {"repository": RELEASE.REPOSITORIES[component], "digest": IDENTITY,
                                   "platforms": {"amd64": IDENTITY, "arm64": IDENTITY}}
                       for component in RELEASE.COMPONENTS},
        })
        for change in ({"tag": f"sha-{REVISION}-123-2"}, {"run": 123}, {"attempt": "x"}, {"validatorIdentity": None}, {"source": None},
                       {"source": {**SOURCE, "clean": False}}, {"source": {**SOURCE, "revision": WORKFLOW_REVISION}},
                       {"images": {key: value for key, value in verified["images"].items() if key != "authoring"}}):
            self.write(plan, {**verified, **change})
            with self.subTest(change=change), self.assertRaises(ValueError):
                RELEASE.registry_result(plan, self.root)
        self.write(plan, verified)
        with self.assertRaises(ValueError):
            RELEASE.registry_result(plan, self.root, ("timescaledb-oss",))
        extension = self.root / "extension"
        extension.mkdir()
        self.write(extension / "plan.json", {**verified, "validatorIdentity": None, "images": {
            "timescaledb-oss": {architecture: IDENTITY for architecture in RELEASE.ARCHITECTURES}}})
        for name in ("timescaledb-oss-amd64.json", "timescaledb-oss-arm64.json", "timescaledb-oss.json"):
            (extension / name).write_bytes((self.root / name.replace("timescaledb-oss", "web")).read_bytes())
        self.assertEqual(RELEASE.registry_result(extension / "plan.json", extension, ("timescaledb-oss",)), {
            "schemaVersion": 1, "sourceRevision": REVISION, "source": SOURCE, "run": "123", "attempt": "1",
            "tag": f"sha-{REVISION}-123-1",
            "images": {"timescaledb-oss": {"repository": "ghcr.io/schmiedmayerlab/trove-timescaledb-oss",
                                           "digest": IDENTITY, "platforms": {"amd64": IDENTITY, "arm64": IDENTITY}}},
        })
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


    def test_extension_publication_pushes_verified_archives_from_release_tags(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/timescaledb-extension.yml").read_text())
        self.assertEqual(workflow["permissions"], {"contents": "read"})
        self.assertNotIn("packages", workflow["jobs"]["verify"].get("permissions", {}))
        # Branch pushes never start the workflow; only release tags, reviewed pull requests and manual runs do.
        self.assertEqual(set(workflow[True]), {"workflow_dispatch", "push", "pull_request"})
        self.assertEqual(workflow[True]["push"], {"tags": ["timescaledb-extension-*.*.*"]})
        job = workflow["jobs"]["publish"]
        self.assertEqual(job["needs"], "verify")
        # A manual run publishes only from a release tag, with the same checks as a tag push.
        release = "startsWith(github.ref, 'refs/tags/timescaledb-extension-') && (github.event_name == 'push' || inputs.publish)"
        self.assertEqual(job["if"], release)
        self.assertEqual(job["environment"], "image-publication")
        self.assertEqual(job["runs-on"], "ubuntu-24.04")
        self.assertEqual(job["permissions"], {"contents": "read", "actions": "read", "packages": "write"})
        checkout = job["steps"][0]
        self.assertTrue(checkout["uses"].startswith("actions/checkout@"))
        self.assertEqual(checkout["with"], {"persist-credentials": False})
        commands = "\n".join(step.get("run", "") for step in job["steps"])
        for forbidden in ("docker build ", "buildx build", "kubectl", ":latest"):
            self.assertNotIn(forbidden, commands)
        self.assertIn("environments/image-publication/deployment-branch-policies", commands)
        self.assertIn('--environment "$environment" "${policies[@]}"', commands)
        self.assertLess(commands.index("release-artifact.py approval"), commands.index("release-artifact.py verify"))
        self.assertLess(commands.index("release-artifact.py verify"), commands.index("docker image push"))
        self.assertLess(commands.index("docker image push"), commands.index("release-artifact.py registry"))
        downloads = [step["with"]["name"] for step in job["steps"]
                     if step.get("uses", "").startswith("actions/download-artifact@")]
        self.assertEqual(downloads, [f"Trove-TimescaleDB-Extension-{architecture}-${{{{ github.run_attempt }}}}"
                                     for architecture in RELEASE.ARCHITECTURES])
        retain = workflow["jobs"]["verify"]["steps"][-1]
        self.assertEqual(retain["with"]["name"], "Trove-TimescaleDB-Extension-${{ matrix.architecture }}-${{ github.run_attempt }}")
        self.assertEqual(" ".join(retain["if"].split()),
                         "${{ success() && ( (github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main' "
                         f"&& inputs.retain_candidate) || ({release})) }}}}")
        self.assertIn(".verification.verified == true", commands)
        self.assertIn('.verification.reason == "valid"', commands)
        self.assertIn('release="${GITHUB_REF_NAME#"timescaledb-extension-$timescaledb-$postgresql."}"', commands)
        self.assertNotIn("GITHUB_EVENT_NAME", commands)
        names = [step.get("name", step.get("uses", "")) for step in job["steps"]]
        tag_check = names.index("Require a signed annotated tag on the verified commit")
        self.assertNotIn("if", job["steps"][tag_check])
        login = next(index for index, step in enumerate(job["steps"])
                     if step.get("uses", "").startswith("docker/login-action@"))
        self.assertLess(tag_check, login)
        self.assertLess(commands.index(".object.sha == $commit"), commands.index("docker image push"))

if __name__ == "__main__":
    unittest.main()
