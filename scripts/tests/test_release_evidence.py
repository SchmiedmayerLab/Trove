# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Release promotion: refused candidates, refused tags and the unchanged handoff to the deployment."""

import contextlib
import copy
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock
import urllib.parse
import zipfile

import yaml


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("release_evidence", ROOT / "scripts/release-evidence.py")
assert SPEC is not None and SPEC.loader is not None
RELEASE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(RELEASE)
ARTIFACT = RELEASE.ARTIFACT
DEPLOY = RELEASE.deploy_function
VERSION = "1.2.0-beta.1"
BASE_IMAGE = "pkg:docker/swift@6.4.4-noble"


def sha256(content: bytes) -> str:
    return "sha256:" + hashlib.sha256(content).hexdigest()


def git(root: Path, *arguments: str) -> str:
    environment = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_SYSTEM": os.devnull}
    return subprocess.run(["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.org", "-c", "gpg.format=ssh",
                           "-c", f"user.signingkey={root / '.git/fixture-key.pub'}", *arguments],
                          cwd=root, env=environment, capture_output=True, text=True, check=True, timeout=30).stdout.strip()


class Registry:
    """The documents of the published images, by repository path and digest."""

    def __init__(self) -> None:
        self.documents: dict[tuple[str, str], bytes] = {}

    def add(self, repository: str, document: object) -> str:
        content = json.dumps(document).encode()
        self.documents[repository.removeprefix("ghcr.io/"), sha256(content)] = content
        return sha256(content)

    def open(self, request, timeout):
        url = urllib.parse.urlsplit(request.full_url)
        if url.path == "/token":
            return contextlib.closing(io.BytesIO(b'{"token": "anonymous"}'))
        path, _, reference = url.path.removeprefix("/v2/").rsplit("/", 2)
        return contextlib.closing(io.BytesIO(self.documents[path, reference]))


class ReleaseEvidenceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        temporary = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temporary.cleanup)
        root = cls.template = Path(temporary.name).resolve() / "template"
        source = root / "source"
        files = {
            "TroveAPI/openapi.yaml": "openapi: 3.1.0\ninfo:\n  title: Trove API\n  version: 1.0.0\n",
            ARTIFACT.VALIDATOR_MANIFEST.as_posix(): json.dumps({"contractRevision": "c" * 40, "validatorVersion": "7.0.6",
                                                                "guideSnapshot": {"packageVersion": "0.10.0"}}),
            **{f"{path}/schema.sql": "CREATE TABLE fixture ();\n" for path in RELEASE.deploy_candidate.SCHEMA_PATHS},
            **{path: json.dumps({"pins": [{"identity": "released", "state": {"version": "1.0.0", "revision": "1" * 40}},
                                          {"identity": "pinned", "state": {"revision": "2" * 40}}]})
               if path.endswith("Package.resolved") else "{}\n" for path in RELEASE.SCANS.INPUTS},
        }
        for name, content in files.items():
            (source / name).parent.mkdir(parents=True, exist_ok=True)
            (source / name).write_text(content)
        git(root, "init", "--quiet", "--initial-branch=main", str(source))
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "fixture", "-f", str(source / ".git/fixture-key")], check=True)
        git(source, "add", ".")
        git(source, "commit", "--quiet", "--no-gpg-sign", "--message", "Fixture")
        cls.revision = git(source, "rev-parse", "HEAD")
        (source / "later.txt").write_text("later\n")
        git(source, "add", ".")
        git(source, "commit", "--quiet", "--no-gpg-sign", "--message", "Later")
        cls.later = git(source, "rev-parse", "HEAD")
        git(source, "update-ref", "refs/remotes/origin/main", cls.later)
        git(source, "checkout", "--quiet", cls.revision)
        cls.registry = Registry()
        cls.publish(root)

    @classmethod
    def publish(cls, root: Path) -> None:
        """Write what the publication job and the GitHub API provide for the fixture commit."""
        inputs = root / "inputs"
        identity = sha256((root / "source" / ARTIFACT.VALIDATOR_MANIFEST).read_bytes())
        plan = {"sourceRevision": cls.revision, "source": ARTIFACT.source_context(root / "source"), "run": "123", "attempt": "1",
                "tag": f"sha-{cls.revision}-123-1", "validatorIdentity": identity, "images": {}}
        candidate = inputs / "candidate"
        for component, repository in ARTIFACT.REPOSITORIES.items():
            combined = []
            plan["images"][component] = {}
            for architecture in ARTIFACT.ARCHITECTURES:
                config = cls.registry.add(repository, {"config": {"Labels": {DEPLOY.REVISION_LABEL: cls.revision}}, "architecture": architecture})
                image = cls.registry.add(repository, {"config": {"digest": config}, "layers": []})
                layers = [{"digest": cls.registry.add(repository, document), "annotations": {"in-toto.io/predicate-type": kind}}
                          for kind, document in ((RELEASE.SBOM, {"of": image}), (RELEASE.PROVENANCE, {
                              "subject": [{"digest": {"sha256": image.removeprefix("sha256:")}}],
                              "predicate": {"buildDefinition": {"resolvedDependencies": [
                                  {"uri": f"{BASE_IMAGE}?platform=linux%2F{architecture}", "digest": {"sha256": "5" * 64}}]}}}))]
                attestation = cls.registry.add(repository, {"layers": layers})
                descriptors = [{"digest": image, "size": 1, "platform": {"os": "linux", "architecture": architecture}},
                               {"digest": attestation, "size": 1, "platform": {"os": "unknown", "architecture": "unknown"},
                                "annotations": {"vnd.docker.reference.type": "attestation-manifest", "vnd.docker.reference.digest": image}}]
                index = cls.registry.add(repository, {"manifests": descriptors})
                plan["images"][component][architecture] = index
                cls.write(candidate / f"{component}-{architecture}.json", {"digest": index, "manifests": descriptors})
                cls.scan(inputs / f"image-scans/{component}-{architecture}", image=index)
                combined += descriptors
            cls.write(candidate / f"{component}.json", {"digest": cls.registry.add(repository, {"manifests": combined}), "manifests": combined})
        cls.write(root / "plan.json", plan)
        cls.write(candidate / "candidate.json", ARTIFACT.registry_result(root / "plan.json", candidate))
        cls.scan(inputs / "dependency-scan", inputs={path: ARTIFACT.digest(root / "source" / path) for path in RELEASE.SCANS.INPUTS})
        cls.write(inputs / "run.json", {"id": 123, "path": ".github/workflows/build-and-test.yml", "head_sha": cls.revision,
                                        "head_branch": "main", "event": "push"})
        names = [*RELEASE.REQUIRED_CHECKS, "API / Swift Test", "iOS Real Stack UI", "Upload Coverage Report"]
        cls.write(inputs / "jobs.json", [{"name": name, "conclusion": "success", "head_sha": cls.revision} for name in names]
                  + [{"name": name, "conclusion": "skipped", "head_sha": cls.revision}
                     for name in ("API / PostgreSQL, Timescale and Full Validator Tests", "Deploy to Development")])
        cls.write(inputs / "approvals.json", [{"state": "approved", "user": {"login": "reviewer"}, "environments": [{"name": "image-publication"}]}])
        cls.write(root / "environment.json", {
            "name": "staging", "deployment_branch_policy": {"protected_branches": False, "custom_branch_policies": True},
            "protection_rules": [{"type": "required_reviewers", "reviewers": [{"type": "User", "reviewer": {"id": 1}}]}]})
        cls.write(root / "policies.json", [{"name": "*.*.*", "type": "tag"}])

    @staticmethod
    def write(path: Path, value: object) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(value))

    @classmethod
    def scan(cls, directory: Path, image: str | None = None, inputs: dict[str, str] | None = None) -> None:
        targets = {"wolfi": "wolfi"} if image else {relative: kind for relative, kind in RELEASE.SCANS.INPUTS.values()}
        cls.write(directory / "vulnerabilities.json", {"SchemaVersion": 2, "Metadata": {"ImageID": image}, "Results": [
            {"Target": target, "Type": kind, "Class": "os-pkgs", "Packages": [{"Name": "package", "Version": "1"}]}
            for target, kind in targets.items()]})
        cls.write(directory / "sbom.cdx.json", {"bomFormat": "CycloneDX", "components": [{"name": "package"}]})
        cls.write(directory / "database.json", {"UpdatedAt": "2026-01-01T00:00:00Z", "NextUpdate": "2026-01-02T00:00:00Z"})
        cls.seal(directory, {"scanner": "trivy", "version": "0.76.2", "image": image, "inputs": inputs or {}, "vulnerabilities": 0,
                             "negativeControlPassed": True, "result": "passed"})

    @classmethod
    def seal(cls, directory: Path, result: dict) -> None:
        cls.write(directory / "result.json", {**result, "reportSHA256": ARTIFACT.digest(directory / "vulnerabilities.json"),
                                              "sbomSHA256": ARTIFACT.digest(directory / "sbom.cdx.json")})

    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve() / "fixture"
        shutil.copytree(self.template, self.root)
        self.source, self.inputs = self.root / "source", self.root / "inputs"

    def verify(self, *, version: str = VERSION, environment: str = "staging", revision: str | None = None,
               tag: dict | None = None, registry: Registry | None = None) -> dict:
        with contextlib.redirect_stdout(io.StringIO()):
            return RELEASE.evidence(self.source, self.inputs, version, environment, revision or self.revision, tag,
                                    self.root / "environment.json", self.root / "policies.json", DEPLOY.Registry(registry or self.registry))

    def change(self, path: Path, /, **changes: object) -> None:
        self.write(path, {**json.loads(path.read_text()), **changes})

    def refuses(self, message: str, **arguments: object) -> None:
        with self.assertRaisesRegex((RELEASE.Refused, DEPLOY.Refused), message):
            self.verify(**arguments)

    def signed(self, version: str = VERSION, revision: str = "") -> dict:
        """Create a signed tag and return what GitHub reports for it."""
        git(self.source, "tag", "--sign", "--message", version, version, revision or self.revision)
        return {"sha": git(self.source, "rev-parse", f"refs/tags/{version}"), "verification": {"verified": True, "reason": "valid"}}

    def test_a_complete_candidate_yields_evidence_for_every_image_and_architecture(self) -> None:
        result = self.verify()
        self.assertEqual((result["version"], result["prerelease"], result["environment"], result["dryRun"], result["tag"]),
                         (VERSION, True, "staging", True, None))
        self.assertEqual(result["source"], {"revision": self.revision, "clean": True,
                                            "treeSHA256": ARTIFACT.source_context(self.source)["treeSHA256"]})
        self.assertEqual(set(result["images"]), set(ARTIFACT.REPOSITORIES))
        candidate = json.loads((self.inputs / "candidate/candidate.json").read_text())
        for component, image in result["images"].items():
            self.assertEqual(image["digest"], candidate["images"][component]["digest"])
            self.assertEqual(set(image["platforms"]), set(ARTIFACT.ARCHITECTURES))
            for architecture, platform in image["platforms"].items():
                self.assertEqual(platform["index"], candidate["images"][component]["platforms"][architecture])
                self.assertEqual(set(platform), {"index", "image", "sbom", "provenance", "buildInputs", "vulnerabilities"})
                self.assertEqual(platform["vulnerabilities"]["findings"], 0)
        self.assertEqual(result["toolchain"], dict.fromkeys(ARTIFACT.ARCHITECTURES, [f"{BASE_IMAGE}@sha256:{'5' * 64}"]))
        self.assertEqual(set(result["dependencies"]["inputs"]), set(RELEASE.SCANS.INPUTS))
        self.assertEqual({pin["package"] for pin in result["dependencies"]["pinsWithoutRelease"]}, {"pinned"})
        self.assertEqual(result["contracts"]["openapi"]["version"], "1.0.0")
        self.assertEqual(result["contracts"]["fhir"]["guideVersion"], "0.10.0")
        self.assertEqual(set(result["contracts"]["databaseSchema"]), set(RELEASE.deploy_candidate.SCHEMA_PATHS))
        for architecture in ARTIFACT.ARCHITECTURES:
            self.assertEqual([check["name"] for check in result["checks"][architecture]],
                             [f"Dev Stack / Docker Compose Smoke Test ({architecture})"])
        self.assertIn("Required Verification", {check["name"] for check in result["checks"]["shared"]})
        self.assertEqual(result["publicationApproval"], [{"environment": "image-publication", "state": "approved"}])
        self.assertNotIn("reviewer", json.dumps(result))
        self.assertTrue(result["recovery"])
        text = RELEASE.notes(result)
        for value in (*(image["digest"] for image in result["images"].values()), *result["recovery"]):
            self.assertIn(value, text)

    def test_version_selects_the_environment(self) -> None:
        for version, expected in (("0.1.0", ("staging", False)), ("1.0.0-beta.1", ("staging", True)), ("0.0.0-dryrun.1", ("staging", True)),
                                  ("1.0.0", ("production", False)), ("12.3.4", ("production", False))):
            self.assertEqual(RELEASE.target(version, "", False), expected)
        for version in ("v1.0.0", "1.0", "1.0.0.0", "01.0.0", "1.0.0-", "1.0.0-01", "1.0.0-a..b", "1.0.0+build", "1.0.0-a_b", "1.0.0\n",
                        "timescaledb-extension-2.32.3-18.1", ""):
            with self.subTest(version=version), self.assertRaisesRegex(RELEASE.Refused, "not a release version"):
                RELEASE.target(version, "", False)
        for version, environment, dry_run in (("1.0.0", "staging", True), ("0.1.0", "production", True), ("1.0.0-rc.1", "production", False),
                                              ("1.0.0-rc.1", "dev", False), ("1.0.0", "other", True)):
            with self.subTest(version=version, environment=environment), self.assertRaisesRegex(RELEASE.Refused, "deploys to"):
                RELEASE.target(version, environment, dry_run)
        self.assertEqual(RELEASE.target("1.0.0-rc.1", "dev", True), ("dev", True))

    def test_a_signed_tag_on_the_candidate_commit_is_accepted(self) -> None:
        tag = self.signed()
        result = self.verify(tag=tag)
        self.assertEqual(result["tag"], {"name": VERSION, "object": tag["sha"], "commit": self.revision, "signatureVerified": True})
        self.assertFalse(result["dryRun"])
        self.refuses("dry run needs an unused version")

    def test_unsigned_lightweight_misplaced_and_unverified_tags_are_refused(self) -> None:
        verified = {"verified": True, "reason": "valid"}
        git(self.source, "tag", VERSION, self.revision)
        self.refuses("lightweight tag", tag={"sha": self.revision, "verification": verified})
        git(self.source, "tag", "--delete", VERSION)
        git(self.source, "tag", "--annotate", "--message", "unsigned", VERSION, self.revision)
        self.refuses("is not signed", tag={"sha": git(self.source, "rev-parse", f"refs/tags/{VERSION}"), "verification": verified})
        git(self.source, "tag", "--delete", VERSION)
        self.refuses("not on the candidate's commit", tag=self.signed(revision=self.later))
        git(self.source, "tag", "--delete", VERSION)
        tag = self.signed()
        for change in ({"sha": "0" * 40}, {"verification": {"verified": False, "reason": "unknown_key"}}, {"verification": None},
                       {"verification": {"verified": True, "reason": "expired_key"}}):
            with self.subTest(change=change):
                self.refuses("GitHub did not verify the signature", tag={**tag, **change})
        # A ref of another name that points to this tag object.
        git(self.source, "update-ref", "refs/tags/1.2.0-beta.2", tag["sha"])
        self.refuses("The tag object names 1.2.0-beta.1", version="1.2.0-beta.2", tag=tag)
        self.refuses("not a release version", version="v1.2.0", tag=self.signed("v1.2.0"))

    def test_commits_outside_main_and_other_candidates_are_refused(self) -> None:
        self.refuses("is not " + self.later, revision=self.later)
        self.refuses("full lowercase commit SHA", revision=self.revision[:12])
        git(self.source, "checkout", "--quiet", "--orphan", "feature")
        git(self.source, "commit", "--quiet", "--no-gpg-sign", "--message", "Feature")
        self.refuses("is not a commit on main", revision=git(self.source, "rev-parse", "HEAD"))
        for change in ({"head_branch": "deployment/feature"}, {"head_sha": self.later}, {"id": 124}, {"path": ".github/workflows/other.yml"}):
            original = (self.inputs / "run.json").read_text()
            self.change(self.inputs / "run.json", **change)
            with self.subTest(change=change):
                self.refuses("not from a Build and Test run")
            (self.inputs / "run.json").write_text(original)

    def test_dirty_or_changed_source_is_refused(self) -> None:
        path = self.inputs / "candidate/candidate.json"
        source = json.loads(path.read_text())["source"]
        for value in ({**source, "clean": False}, None):
            self.change(path, source=value)
            with self.subTest(source=value):
                self.refuses("not from the clean expected source")
        self.change(path, source={**source, "treeSHA256": "0" * 64})
        self.refuses("not built from the unchanged commit")

    def test_every_image_needs_complete_evidence_for_both_architectures(self) -> None:
        for component in ARTIFACT.REPOSITORIES:
            for architecture in ARTIFACT.ARCHITECTURES:
                directory = self.inputs / f"image-scans/{component}-{architecture}"
                for name in ("result.json", "vulnerabilities.json", "sbom.cdx.json", "database.json"):
                    moved = directory / f"{name}.missing"
                    (directory / name).rename(moved)
                    with self.subTest(missing=(component, architecture, name)):
                        self.refuses(f"The {architecture} image scan of {component} is not complete evidence")
                    moved.rename(directory / name)
        directory = self.inputs / "image-scans/web-arm64"
        result = json.loads((directory / "result.json").read_text())
        for change in ({"vulnerabilities": 1}, {"result": "failed"}, {"negativeControlPassed": False}):
            self.write(directory / "result.json", {**result, **change})
            with self.subTest(change=change):
                self.refuses("arm64 image scan of web is not complete evidence")
        report = json.loads((directory / "vulnerabilities.json").read_text())
        report["Results"][0]["Vulnerabilities"] = [{"VulnerabilityID": "CVE-2026-0001", "PkgName": "package", "Severity": "LOW"}]
        self.write(directory / "vulnerabilities.json", report)
        self.seal(directory, result)
        self.refuses("it lists findings")

    def test_a_substituted_architecture_is_refused(self) -> None:
        scans = self.inputs / "image-scans"
        shutil.rmtree(scans / "server-arm64")
        shutil.copytree(scans / "server-amd64", scans / "server-arm64")
        self.refuses("arm64 image scan of server is not complete evidence")
        shutil.copytree(self.template / "inputs", self.inputs, dirs_exist_ok=True)
        candidate = self.inputs / "candidate"
        shutil.copyfile(candidate / "server-amd64.json", candidate / "server-arm64.json")
        self.refuses("published candidate is incomplete")
        path = candidate / "candidate.json"
        images = json.loads(path.read_text())["images"]
        images["server"]["platforms"]["arm64"] = images["server"]["platforms"]["amd64"]
        self.change(path, images=images)
        self.refuses("published candidate is incomplete")
        del images["server"]["platforms"]["arm64"]
        self.change(path, images=images)
        self.refuses("published candidate is incomplete")
        del images["server"]
        self.change(path, images=images)
        self.refuses("published candidate is incomplete")

    def test_missing_sbom_or_provenance_in_the_registry_is_refused(self) -> None:
        repository = ARTIFACT.REPOSITORIES["authoring"]
        path = repository.removeprefix("ghcr.io/")
        candidate = json.loads((self.inputs / "candidate/authoring.json").read_text())
        attestation = candidate["manifests"][3]["digest"]
        for removed, message in ((RELEASE.SBOM, "has no SBOM"), (RELEASE.PROVENANCE, "has no provenance")):
            registry = Registry()
            registry.documents = dict(self.registry.documents)
            document = json.loads(registry.documents[path, attestation])
            document["layers"] = [layer for layer in document["layers"] if layer["annotations"]["in-toto.io/predicate-type"] != removed]
            registry.documents[path, attestation] = json.dumps(document).encode()
            with self.subTest(removed=removed):
                self.refuses("content with another digest", registry=registry)
                # The same document when its digest matches.
                with mock.patch.object(DEPLOY, "sha256", side_effect=lambda content: next(
                        key[1] for key, value in registry.documents.items() if value == content)):
                    self.refuses("arm64 image of .*" + message, registry=registry)

    def test_dependencies_must_match_the_commit_without_findings(self) -> None:
        directory = self.inputs / "dependency-scan"
        result = json.loads((directory / "result.json").read_text())
        for change, message in (({"vulnerabilities": 1}, "without findings"), ({"result": "failed"}, "without findings"),
                                ({"inputs": {}}, "declared dependency input"), ({"sbomSHA256": "0" * 64}, "sbom.cdx.json changed"),
                                ({"inputs": {**result["inputs"], "TroveWeb/package-lock.json": "0" * 64}}, "differs from the commit")):
            self.write(directory / "result.json", {**result, **change})
            with self.subTest(change=change):
                self.refuses(message)
        shutil.rmtree(directory)
        self.refuses("dependency scan is not complete evidence")

    def test_failed_skipped_and_missing_checks_are_refused(self) -> None:
        jobs = json.loads((self.inputs / "jobs.json").read_text())
        for conclusion in ("failure", "cancelled", None):
            changed = copy.deepcopy(jobs)
            changed[0]["conclusion"] = conclusion
            with self.subTest(conclusion=conclusion), self.assertRaisesRegex(RELEASE.Refused, "check .* is"):
                RELEASE.checks(changed, self.revision)
        for name in RELEASE.REQUIRED_CHECKS:
            with self.subTest(missing=name), self.assertRaisesRegex(RELEASE.Refused, "no successful check"):
                RELEASE.checks([job for job in jobs if job["name"] != name], self.revision)
        partial = [{**job, "conclusion": "skipped"} if job["name"] == "iOS Real Stack UI" else job for job in jobs]
        with self.assertRaisesRegex(RELEASE.Refused, "skipped iOS Real Stack UI"):
            RELEASE.checks(partial, self.revision)
        with self.assertRaisesRegex(RELEASE.Refused, "another commit"):
            RELEASE.checks(jobs, self.later)

    def test_missing_approvals_are_refused(self) -> None:
        for approvals in ([], [{"state": "rejected", "environments": [{"name": "image-publication"}]}],
                          [{"state": "approved", "environments": [{"name": "dev"}]}], {}):
            self.write(self.inputs / "approvals.json", approvals)
            with self.subTest(approvals=approvals):
                self.refuses("no approval of the candidate's publication")
        shutil.copytree(self.template / "inputs", self.inputs, dirs_exist_ok=True)
        for policies in ([{"name": "main", "type": "branch"}], [{"name": "timescaledb-*", "type": "tag"}]):
            self.write(self.root / "policies.json", policies)
            with self.subTest(policies=policies):
                self.refuses("does not admit the tag")
        self.write(self.root / "policies.json", [{"name": "*", "type": "tag"}])
        self.refuses("does not require an approval")
        self.change(self.root / "environment.json", protection_rules=[])
        self.refuses("does not require an approval")

    def test_collect_takes_the_newest_complete_run_of_the_commit(self) -> None:
        archives = {}
        for number, (name, directory) in enumerate(RELEASE.INPUTS.items(), start=1):
            content = io.BytesIO()
            with zipfile.ZipFile(content, "w") as archive:
                for path in sorted((self.inputs / directory).rglob("*.json")):
                    archive.write(path, path.relative_to(self.inputs / directory))
            archives[number] = (name, content.getvalue())
        listed = [{"id": number, "name": name, "expired": False, "digest": sha256(content)} for number, (name, content) in archives.items()]
        run = json.loads((self.inputs / "run.json").read_text())
        jobs = json.loads((self.inputs / "jobs.json").read_text())

        def answer(path: str, *_: str) -> bytes:
            if path.startswith("actions/workflows/"):
                self.assertIn(f"branch=main&head_sha={self.revision}", path)
                return json.dumps({"workflow_runs": [run, {**run, "id": 124}]}).encode()
            if match := re.fullmatch(r"actions/artifacts/(\d+)/zip", path):
                return archives[int(match[1])][1]
            if path.startswith("actions/runs/123/artifacts"):
                return json.dumps([{"artifacts": listed}]).encode()
            if path.startswith("actions/runs/124/artifacts"):
                return json.dumps([{"artifacts": [{**item, "expired": True} for item in listed]}]).encode()
            if path.startswith("actions/runs/123/attempts/1/jobs"):
                return json.dumps([{"jobs": jobs}]).encode()
            self.assertEqual(path, "actions/runs/123/approvals")
            return (self.inputs / "approvals.json").read_bytes()

        def collect(name: str) -> Path:
            output = self.root / name
            output.mkdir()
            with contextlib.redirect_stdout(io.StringIO()), mock.patch.object(RELEASE, "api", side_effect=answer):
                RELEASE.collect(self.revision, output)
            return output / "inputs"

        self.inputs = collect("complete")
        self.verify()
        jobs[0]["conclusion"] = "failure"
        with self.assertRaisesRegex(RELEASE.Refused, "No Build and Test run .* run 124 no longer has .* run 123: The candidate's check"):
            collect("failed")
        jobs[0]["conclusion"] = "success"
        listed[0]["digest"] = "sha256:" + "0" * 64
        with self.assertRaisesRegex(RELEASE.Refused, "is damaged"):
            collect("damaged")
        listed.clear()
        with self.assertRaisesRegex(RELEASE.Refused, "No Build and Test run on main published a complete candidate"):
            collect("missing")

    def test_the_deployment_receives_the_candidate_digests_unchanged(self) -> None:
        result = self.verify(tag=self.signed())
        path = self.inputs / "candidate/candidate.json"
        self.assertEqual(path.read_bytes(), (self.template / "inputs/candidate/candidate.json").read_bytes())
        request = RELEASE.deploy_candidate.function_request(str(path), self.revision)
        self.assertEqual({component: image["digest"] for component, image in request["images"].items()},
                         {component: image["digest"] for component, image in result["images"].items()})
        workflow = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())
        verify, deploy = workflow["jobs"]["verify"], workflow["jobs"]["deploy"]
        self.assertEqual(deploy["uses"], "./.github/workflows/deploy.yml")
        self.assertEqual(deploy["with"], {"environment": "${{ needs.verify.outputs.environment }}",
                                          "evidence-artifact-id": "${{ needs.verify.outputs.candidate-artifact-id }}",
                                          "tag-object": "${{ needs.verify.outputs.tag-object }}"})
        self.assertEqual(verify["outputs"]["environment"], "${{ steps.target.outputs.environment }}")
        self.assertEqual(verify["outputs"]["candidate-artifact-id"], "${{ steps.candidate.outputs.artifact-id }}")
        upload = next(step for step in verify["steps"] if step.get("id") == "candidate")
        self.assertEqual(upload["with"]["path"], "${{ runner.temp }}/release/inputs/candidate")
        self.assertEqual(RELEASE.INPUTS["Trove-Published-Candidate"], "candidate")

    def test_only_a_tag_publishes_and_nothing_is_built(self) -> None:
        source = (ROOT / ".github/workflows/release.yml").read_text()
        workflow = yaml.safe_load(source)
        # PyYAML's YAML 1.1 reader interprets the unquoted workflow key 'on' as True.
        self.assertEqual(set(workflow[True]), {"push", "workflow_dispatch"})
        self.assertEqual(workflow[True]["push"], {"tags": ["[0-9]+.[0-9]+.[0-9]+", "[0-9]+.[0-9]+.[0-9]+-*"]})
        self.assertTrue(workflow[True]["workflow_dispatch"]["inputs"]["environment"]["required"])
        self.assertEqual(workflow["permissions"], {"contents": "read"})
        jobs = workflow["jobs"]
        self.assertEqual(set(jobs), {"verify", "publish", "deploy", "documentation"})
        # A manual run reaches only the verification, whose token cannot write.
        self.assertEqual(jobs["verify"]["permissions"], {"actions": "read", "contents": "read"})
        self.assertNotIn("environment", jobs["verify"])
        for name in ("publish", "deploy", "documentation"):
            with self.subTest(job=name):
                self.assertTrue(jobs[name]["if"].startswith("github.event_name == 'push'"))
                self.assertNotIn("||", jobs[name]["if"])
                self.assertIn("verify", [jobs[name]["needs"]] if isinstance(jobs[name]["needs"], str) else jobs[name]["needs"])
        self.assertEqual(jobs["publish"]["permissions"], {"contents": "write"})
        for forbidden in ("docker build", "docker push", "imagetools", "packages: write", "git push", "git tag", "secrets.", "github.actor"):
            self.assertNotIn(forbidden, source)
        self.assertEqual(source.count("gh release create"), 1)
        self.assertIn("--verify-tag", source)
        # The release is created only while the tag still names the verified object.
        publish = jobs["publish"]["steps"][-1]
        self.assertEqual(publish["env"]["TAG_OBJECT"], "${{ needs.verify.outputs.tag-object }}")
        self.assertLess(publish["run"].index('"$current" != "$TAG_OBJECT"'), publish["run"].index("gh release create"))
        # A called workflow runs at the commit of this run; dispatching it would resolve the tag again.
        self.assertEqual(jobs["documentation"]["uses"], "./.github/workflows/documentation.yml")
        self.assertNotIn("gh workflow run", source)


if __name__ == "__main__":
    unittest.main()
