# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Image handoff boundaries, including incomplete and altered candidates."""

import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from datetime import datetime, timedelta, timezone

import yaml


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("release_artifact", ROOT / "scripts/release-artifact.py")
assert SPEC is not None and SPEC.loader is not None
RELEASE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(RELEASE)
REVISION = "a" * 40
IDENTITY = "sha256:" + "b" * 64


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

    def candidate(self, architecture: str = "amd64", component: str = "server") -> Path:
        directory = self.root / architecture / component
        scan = directory / "scan"
        scan.mkdir(parents=True)
        self.write(scan / "vulnerabilities.json", {"Metadata": {"ImageID": IDENTITY}})
        self.write(scan / "sbom.cdx.json", {"bomFormat": "CycloneDX"})
        self.write(scan / "database.json", {"NextUpdate": (datetime.now(timezone.utc) + timedelta(hours=1)).isoformat()})
        self.write(scan / "result.json", {
            "result": "passed", "vulnerabilities": 0, "negativeControlPassed": True, "image": IDENTITY,
            "reportSHA256": RELEASE.digest(scan / "vulnerabilities.json"),
            "sbomSHA256": RELEASE.digest(scan / "sbom.cdx.json"),
        })
        self.archive(directory / "image.tar")
        self.write(directory / "artifact.json", {
            "schemaVersion": 1, "component": component, "architecture": architecture,
            "source": {"revision": REVISION, "clean": True, "treeSHA256": "c" * 64},
            "run": "123", "attempt": "1", "image": IDENTITY,
            "archiveSHA256": RELEASE.digest(directory / "image.tar"),
            "evidence": {name: RELEASE.digest(scan / name) for name in RELEASE.EVIDENCE},
        })
        return directory

    def verify(self, directory: Path) -> dict[str, object]:
        return RELEASE.verify(directory, "server", "amd64", REVISION, "123", "1")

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
        # The signed-run artifact envelope is valid, but image.tar lacks the OCI layout.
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

    def test_all_components_and_architectures_are_required(self) -> None:
        self.candidate()
        with self.assertRaises(ValueError):
            RELEASE.verify_set(self.root, REVISION, "123", "1")
        for architecture, component in (("amd64", "web"), ("arm64", "server"), ("arm64", "web")):
            self.candidate(architecture, component)
        result = RELEASE.verify_set(self.root, REVISION, "123", "1")
        self.assertEqual(set(result["images"]), {"server", "web"})
        self.assertEqual(result["tag"], "sha-" + REVISION + "-123-1")
        path = self.root / "arm64/web/artifact.json"
        altered = RELEASE.object_file(path)
        altered["source"]["treeSHA256"] = "d" * 64
        self.write(path, altered)
        with self.assertRaises(ValueError):
            RELEASE.verify_set(self.root, REVISION, "123", "1")

    def test_registry_preserves_runtime_and_attestation_descriptors(self) -> None:
        plan = self.root / "plan.json"
        self.write(plan, {"sourceRevision": REVISION, "images": {
            component: {architecture: IDENTITY for architecture in RELEASE.ARCHITECTURES}
            for component in RELEASE.COMPONENTS
        }})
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
        self.assertEqual(RELEASE.registry_result(plan, self.root)["sourceRevision"], REVISION)
        with self.assertRaises(ValueError):
            RELEASE.registry_result(plan, self.root, ("timescaledb-oss",))
        extension = self.root / "extension"
        extension.mkdir()
        self.write(extension / "plan.json", {"sourceRevision": REVISION, "images": {
            "timescaledb-oss": {architecture: IDENTITY for architecture in RELEASE.ARCHITECTURES}}})
        for name in ("timescaledb-oss-amd64.json", "timescaledb-oss-arm64.json", "timescaledb-oss.json"):
            (extension / name).write_bytes((self.root / name.replace("timescaledb-oss", "web")).read_bytes())
        self.assertEqual(RELEASE.registry_result(extension / "plan.json", extension, ("timescaledb-oss",)),
                         {"sourceRevision": REVISION, "images": {"timescaledb-oss": IDENTITY}})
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
        environment = {"name": "candidate-publication", "deployment_branch_policy": {"protected_branches": True},
                       "protection_rules": [{"type": "required_reviewers", "prevent_self_review": True,
                                             "reviewers": [{"type": "User", "reviewer": {"login": "reviewer"}}]}]}
        self.write(path, environment)
        RELEASE.approval_environment(path, "candidate-publication")
        self.write(path, {**environment, "protection_rules": [{"type": "required_reviewers", "prevent_self_review": False,
                                                               "reviewers": [{"type": "Team", "reviewer": {"slug": "maintainers"}}]}]})
        RELEASE.approval_environment(path, "candidate-publication")
        for reviewer in ({"type": "User", "reviewer": {"id": 1}}, {"type": "Team", "reviewer": {"id": 2, "slug": ""}}):
            self.write(path, {**environment, "protection_rules": [{"type": "required_reviewers", "reviewers": [reviewer]}]})
            RELEASE.approval_environment(path, "candidate-publication")
        unidentified = ({"type": "User", "reviewer": {}}, {"type": "User", "reviewer": {"login": ""}},
                        {"type": "User", "reviewer": {"login": " "}}, {"type": "User", "reviewer": {"slug": "maintainers"}},
                        {"type": "Team", "reviewer": {"login": "reviewer"}}, {"type": "Team", "reviewer": {"slug": None}},
                        {"type": "User", "reviewer": {"id": "1"}}, {"type": "User", "reviewer": {"id": True}},
                        {"type": "User", "reviewer": {"id": 1.0}})
        for reviewer in unidentified:
            self.write(path, {**environment, "protection_rules": [{"type": "required_reviewers", "reviewers": [
                {"type": "User", "reviewer": {"login": "reviewer"}}, reviewer]}]})
            with self.assertRaises(ValueError):
                RELEASE.approval_environment(path, "candidate-publication")
        for change in ({"name": "other"}, {"protection_rules": []}, {"deployment_branch_policy": None},
                       {"protection_rules": [{"type": "required_reviewers", "prevent_self_review": False, "reviewers": []}]},
                       {"protection_rules": [{"type": "required_reviewers"}]},
                       {"protection_rules": [{"type": "required_reviewers", "reviewers": None}]},
                       {"protection_rules": [{"type": "required_reviewers", "reviewers": [{}]}]},
                       {"protection_rules": [{"type": "required_reviewers", "reviewers": [None]}]},
                       {"protection_rules": [{"type": "required_reviewers", "reviewers": [{"type": "User"}]}]},
                       {"protection_rules": [{"type": "branch_policy", "reviewers": [{"type": "User"}]}]},
                       {"deployment_branch_policy": {"protected_branches": False, "custom_branch_policies": True}}):
            self.write(path, {**environment, **change})
            with self.assertRaises(ValueError):
                RELEASE.approval_environment(path, "candidate-publication")

    def test_image_publication_requires_review_and_exact_ref_policies(self) -> None:
        path = self.root / "environment.json"
        policies = self.root / "policies.json"
        environment = {"name": "image-publication",
                       "deployment_branch_policy": {"protected_branches": False, "custom_branch_policies": True},
                       "protection_rules": [{"type": "required_reviewers",
                                             "reviewers": [{"type": "User", "reviewer": {"id": 1}}]}]}
        self.write(path, environment)
        accepted = [{"type": "branch", "name": "main"}, {"type": "branch", "name": "deployment/revision-endpoint"},
                    {"type": "tag", "name": "timescaledb-extension-*.*.*"}]
        self.write(policies, {"total_count": 3, "branch_policies": accepted})
        RELEASE.approval_environment(path, "image-publication", policies)
        self.write(policies, {"total_count": 1, "branch_policies": accepted[2:]})
        RELEASE.approval_environment(path, "image-publication", policies)
        for count in (4, None, "3", True):
            self.write(policies, {"total_count": count, "branch_policies": accepted})
            with self.subTest(count=count), self.assertRaises(ValueError):
                RELEASE.approval_environment(path, "image-publication", policies)
        self.write(policies, {"total_count": 3, "branch_policies": accepted})
        with self.assertRaises(ValueError):
            RELEASE.approval_environment(path, "image-publication")
        with self.assertRaises(ValueError):
            RELEASE.approval_environment(path, "candidate-publication", policies)
        with self.assertRaises(ValueError):
            RELEASE.approval_environment(path, "other", policies)
        for entries in ([], None, [None], [{"type": "tag", "name": "main"}], [{"type": "tag", "name": "*"}],
                        [{"type": "tag", "name": "timescaledb-extension-*"}], [{"type": "branch", "name": "*"}],
                        [{"type": "branch", "name": "timescaledb-extension-*.*.*"}],
                        [{"type": "branch", "name": "release/*"}], [{"type": "branch", "name": "main"},
                                                                     {"type": "branch", "name": "[a-z]*"}],
                        [{"type": "branch"}]):
            self.write(policies, {"total_count": len(entries) if isinstance(entries, list) else 0,
                                  "branch_policies": entries})
            with self.subTest(entries=entries), self.assertRaises(ValueError):
                RELEASE.approval_environment(path, "image-publication", policies)
        self.write(path, {**environment, "protection_rules": []})
        self.write(policies, {"total_count": 1, "branch_policies": [{"type": "branch", "name": "main"}]})
        with self.assertRaises(ValueError):
            RELEASE.approval_environment(path, "image-publication", policies)

    def test_extension_set_requires_both_architectures_from_one_source(self) -> None:
        self.candidate(component="timescaledb-oss")
        with self.assertRaises(ValueError):
            RELEASE.verify_set(self.root, REVISION, "123", "1", ("timescaledb-oss",))
        self.candidate("arm64", "timescaledb-oss")
        result = RELEASE.verify_set(self.root, REVISION, "123", "1", ("timescaledb-oss",))
        self.assertEqual(result, {"sourceRevision": REVISION, "tag": f"sha-{REVISION}-123-1",
                                  "images": {"timescaledb-oss": {"amd64": IDENTITY, "arm64": IDENTITY}}})
        with self.assertRaises(ValueError):
            RELEASE.verify_set(self.root, REVISION, "123", "1")
        path = self.root / "arm64/timescaledb-oss/artifact.json"
        altered = RELEASE.object_file(path)
        altered["source"]["treeSHA256"] = "d" * 64
        self.write(path, altered)
        with self.assertRaises(ValueError):
            RELEASE.verify_set(self.root, REVISION, "123", "1", ("timescaledb-oss",))

    def test_extension_publication_pushes_verified_archives_after_both_architectures(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/timescaledb-extension.yml").read_text())
        self.assertEqual(workflow["permissions"], {"contents": "read"})
        self.assertNotIn("packages", workflow["jobs"]["verify"].get("permissions", {}))
        job = workflow["jobs"]["publish"]
        self.assertEqual(job["needs"], "verify")
        tag_push = "github.event_name == 'push' && startsWith(github.ref, 'refs/tags/timescaledb-extension-')"
        self.assertEqual(workflow[True]["push"], {"tags": ["timescaledb-extension-*.*.*"]})
        self.assertEqual(job["if"], f"(github.event_name == 'workflow_dispatch' && inputs.publish) || ({tag_push})")
        self.assertEqual(job["environment"], "image-publication")
        self.assertEqual(job["runs-on"], "ubuntu-24.04")
        self.assertEqual(job["permissions"], {"contents": "read", "actions": "read", "packages": "write"})
        checkout = job["steps"][0]
        self.assertTrue(checkout["uses"].startswith("actions/checkout@"))
        self.assertEqual(checkout["with"], {"persist-credentials": False})
        commands = "\n".join(step.get("run", "") for step in job["steps"])
        for forbidden in ("docker build ", "buildx build", "kubectl", ":latest"):
            self.assertNotIn(forbidden, commands)
        self.assertIn("approval --name image-publication", commands)
        self.assertLess(commands.index("release-artifact.py approval"), commands.index("release-artifact.py verify"))
        self.assertLess(commands.index("release-artifact.py verify"), commands.index("docker image push"))
        self.assertLess(commands.index("docker image push"), commands.index("release-artifact.py registry"))
        downloads = [step["with"]["name"] for step in job["steps"]
                     if step.get("uses", "").startswith("actions/download-artifact@")]
        self.assertEqual(downloads, [f"Trove-TimescaleDB-Extension-{architecture}-${{{{ github.run_attempt }}}}"
                                     for architecture in RELEASE.ARCHITECTURES])
        retain = workflow["jobs"]["verify"]["steps"][-1]
        self.assertEqual(retain["with"]["name"], "Trove-TimescaleDB-Extension-${{ matrix.architecture }}-${{ github.run_attempt }}")
        self.assertIn("inputs.publish", retain["if"])
        self.assertIn(tag_push, retain["if"])
        self.assertIn(".verification.verified == true", commands)
        self.assertIn('.verification.reason == "valid"', commands)
        self.assertIn('if [[ "$GITHUB_REF" == refs/tags/* ]]; then', commands)
        self.assertNotIn("GITHUB_EVENT_NAME", commands)
        names = [step.get("name", step.get("uses", "")) for step in job["steps"]]
        tag_check = names.index("Require a signed annotated tag on the verified commit")
        self.assertEqual(job["steps"][tag_check]["if"], "startsWith(github.ref, 'refs/tags/')")
        login = next(index for index, step in enumerate(job["steps"])
                     if step.get("uses", "").startswith("docker/login-action@"))
        self.assertLess(tag_check, login)
        self.assertLess(commands.index(".object.sha == $commit"), commands.index("docker image push"))

    def test_publication_consumes_both_tested_architectures_without_build_or_deployment(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/publish-images.yml").read_text())
        job = workflow["jobs"]["publish"]
        self.assertEqual(job["if"],
                         "github.event_name == 'push' && github.ref == 'refs/heads/main' && "
                         "vars.TROVE_CANDIDATE_PUBLICATION_ENABLED == 'true'")
        self.assertEqual(job["environment"], "candidate-publication")
        commands = "\n".join(step.get("run", "") for step in job["steps"])
        self.assertNotIn("docker build ", commands)
        self.assertNotIn("buildx build", commands)
        self.assertNotIn("kubectl", commands)
        self.assertIn("docker image load", commands)
        self.assertIn("docker image push", commands)
        self.assertLess(commands.index("release-artifact.py verify"), commands.index("docker image push"))
        artifacts = [step["with"]["name"] for step in job["steps"] if step.get("uses", "").startswith("actions/download-artifact@")]
        self.assertEqual(set(artifacts), {"Trove-Candidates-amd64", "Trove-Candidates-arm64"})
        stack = yaml.safe_load((ROOT / ".github/workflows/dev-stack.yml").read_text())["jobs"]["smoke-test"]
        self.assertEqual({entry["architecture"] for entry in stack["strategy"]["matrix"]["include"]}, {"amd64", "arm64"})
        commands = "\n".join(step.get("run", "") for step in stack["steps"])
        self.assertLess(commands.index("npm run test:e2e"), commands.index("release-artifact.py package"))
        self.assertIn("--provenance=mode=max --sbom=true", commands)


if __name__ == "__main__":
    unittest.main()
