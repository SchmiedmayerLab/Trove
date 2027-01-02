# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Verify that a published candidate can become a release and write the release evidence.

    collect  Find the published candidate of a commit on main and download its evidence.
    verify   Check the version, the tag, the target environment and the evidence,
             read the images back from the registry and write release-evidence.json
             and release-notes.md.

Both commands only read. The Release workflow (.github/workflows/release.yml) runs
them for a release tag and for a dry run; a dry run has no tag. GitHub decides who
may create a release tag and who approves a deployment, so nothing here checks a person.
"""

import argparse
import fnmatch
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "TroveInfrastructure/tools"))
import deploy_candidate  # noqa: E402
import deploy_function  # noqa: E402


def script(name: str):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), ROOT / f"scripts/{name}.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


ARTIFACT = script("release-artifact")
SCANS = script("check-vulnerabilities")

NUMBER = r"(?:0|[1-9][0-9]*)"
IDENTIFIER = rf"(?:{NUMBER}|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
VERSION = re.compile(rf"({NUMBER})\.{NUMBER}\.{NUMBER}(-{IDENTIFIER}(?:\.{IDENTIFIER})*)?")
WORKFLOW = "build-and-test.yml"
# The tag policies of each release environment, as TroveInfrastructure/AWS.md documents them.
TAG_POLICIES = {"staging": {"0.*.*", "1.*.*-*"}, "production": {"1.*.*"}}
# The artifacts of a candidate's run and the directory that each is written to.
CANDIDATE, IMAGE_SCANS, DEPENDENCY_SCAN = "Trove-Published-Candidate", "Trove-Publication-Scans", "Trove-Dependency-Verification"
INPUTS = {CANDIDATE: "candidate", IMAGE_SCANS: "image-scans", DEPENDENCY_SCAN: "dependency-scan"}
# The development deployment follows the publication and is not a check of the candidate.
NOT_A_CHECK = "Deploy to Development"
REQUIRED_CHECKS = ("Required Verification", "Publish Verified Images / Publish the Verified Candidate",
                   *(f"Dev Stack / Docker Compose Smoke Test ({architecture})" for architecture in ARTIFACT.ARCHITECTURES))
SBOM, PROVENANCE = "https://spdx.dev/Document", "https://slsa.dev/provenance/v1"
OPENAPI = "TroveAPI/openapi.yaml"
# The job that requires every shard of the real-store tests; the first shard runs the recovery queries.
RECOVERY_CHECK = "Server / PostgreSQL, Timescale and Full Validator Tests"
RECOVERY_QUERIES = {
    True: "The candidate's checks ran the recovery queries on synthetic data in a disposable PostgreSQL database. They restored no backup.",
    False: "The candidate's run skipped the Server tests, so it did not run the recovery queries.",
}
RECOVERY = (
    "No restore of the target environment's databases, artifacts, keys or certificates is part of this evidence. "
    "The environment's deployment evidence record holds its restore test.",
    "A restore goes to the latest recoverable point and loses the changes made after it, including erasures and revocations.",
)


class Refused(Exception):
    """The candidate cannot become a release; the message says why."""


def require(condition: object, message: str) -> None:
    if not condition:
        raise Refused(message)


def named(entries: object, *fields: str) -> bool:
    """Whether this is a list with entries, and each is an object with text in these fields."""
    return isinstance(entries, list) and len(entries) > 0 and all(
        isinstance(entry, dict) and all(isinstance(entry.get(field), str) and entry[field].strip() for field in fields) for entry in entries)


def git(root: Path, *arguments: str) -> bytes:
    result = subprocess.run(["git", *arguments], cwd=root, capture_output=True, timeout=120, check=False)
    require(result.returncode == 0, f"git {arguments[0]} failed: {result.stderr.decode().strip()}")
    return result.stdout


def target(version: str, environment: str, dry_run: bool) -> tuple[str, bool]:
    """The environment a version deploys to, and whether it is a prerelease."""
    match = VERSION.fullmatch(version)
    require(match, f"{version!r} is not a release version such as 1.2.0 or 1.2.0-beta.1.")
    prerelease = match[2] is not None
    selected = "staging" if prerelease or match[1] == "0" else "production"
    if environment:
        require(environment == selected or (dry_run and environment == "dev"),
                f"{version} deploys to {selected}, not to {environment}.")
    return environment or selected, prerelease


def signed_tag(root: Path, version: str, revision: str, verification: dict) -> dict[str, object]:
    """Require a signed annotated tag of this version on this commit, with a signature that GitHub verified."""
    reference = f"refs/tags/{version}"
    require(git(root, "cat-file", "-t", reference).strip() == b"tag", f"{version} is a lightweight tag; a release needs a signed annotated tag.")
    identity = git(root, "rev-parse", reference).decode().strip()
    headers, _, message = git(root, "cat-file", "tag", reference).decode().partition("\n\n")
    fields = dict(line.split(" ", 1) for line in headers.splitlines() if " " in line)
    require(fields.get("tag") == version, f"The tag object names {fields.get('tag')}, not {version}.")
    require(fields.get("type") == "commit" and fields.get("object") == revision,
            f"{version} is on {fields.get('object')}, not on the candidate's commit {revision}.")
    require(re.search(r"^-----BEGIN (SSH|PGP) SIGNATURE-----$", message, re.MULTILINE), f"{version} is not signed.")
    signature = verification.get("verification")
    require(verification.get("sha") == identity and isinstance(signature, dict)
            and signature.get("verified") is True and signature.get("reason") == "valid",
            f"GitHub did not verify the signature of {version}.")
    return {"name": version, "object": identity, "commit": revision, "signatureVerified": True}


def approval_boundary(path: Path, policies: Path | None, environment: str, version: str) -> None:
    """Require reviewers and named refs for the environment, and that a release tag may deploy to it."""
    try:
        ARTIFACT.approval_environment(path, policies, environment)
    except ValueError as error:
        raise Refused(f"The GitHub environment {environment} does not require an approval: {error}.") from None
    if environment != "dev":
        admitted = json.loads(policies.read_text()) if policies else []
        require(all(entry["type"] == "tag" for entry in admitted), f"The GitHub environment {environment} admits branches; it must admit only tags.")
        undocumented = sorted({entry["name"] for entry in admitted} - TAG_POLICIES[environment])
        require(not undocumented, f"The GitHub environment {environment} admits the tags {', '.join(undocumented)}; "
                                  f"its documented tag policies are {', '.join(sorted(TAG_POLICIES[environment]))}.")
        require(any(fnmatch.fnmatchcase(version, entry["name"]) for entry in admitted),
                f"The GitHub environment {environment} does not admit the tag {version}.")


def checks(jobs: object, revision: str) -> dict[str, list[dict[str, str]]]:
    """The candidate's checks per architecture. Required Verification decides which components a commit may skip."""
    require(isinstance(jobs, list) and jobs, "The candidate's run lists no jobs.")
    result: dict[str, list[dict[str, str]]] = {architecture: [] for architecture in (*ARTIFACT.ARCHITECTURES, "shared")}
    for job in sorted(jobs, key=lambda item: item["name"]):
        name, conclusion = job["name"], job["conclusion"]
        require(job["head_sha"] == revision, "The candidate's run is for another commit.")
        if name.split(" / ")[0] == NOT_A_CHECK:
            continue
        require(conclusion in ("success", "skipped"), f"The candidate's check {name} is {conclusion or 'not complete'}.")
        architecture = next((item for item in ARTIFACT.ARCHITECTURES if name.endswith(f"({item})")), "shared")
        result[architecture].append({"name": name, "conclusion": conclusion})
    passed = {check["name"] for group in result.values() for check in group if check["conclusion"] == "success"}
    for name in REQUIRED_CHECKS:
        require(name in passed, f"The candidate's run has no successful check {name}.")
    return result


def publication_approval(approvals: object) -> list[dict[str, str]]:
    """The approvals of the candidate's run by environment. Who approved stays in GitHub."""
    granted = sorted({environment["name"] for approval in approvals if approval["state"] == "approved"
                      for environment in approval["environments"]}) if isinstance(approvals, list) else []
    require(ARTIFACT.ENVIRONMENT in granted, "GitHub records no approval of the candidate's publication.")
    return [{"environment": name, "state": "approved"} for name in granted]


def published_candidate(directory: Path, revision: str) -> dict:
    """The candidate record, after deriving it again from the registry descriptors that the publication retained."""
    candidate = ARTIFACT.object_file(directory / "candidate.json")
    require(candidate.get("sourceRevision") == revision, f"The published candidate is not {revision}.")
    images = candidate.get("images")
    require(isinstance(images, dict) and all(isinstance(image, dict) for image in images.values()), "The candidate lists no images.")
    try:
        with tempfile.TemporaryDirectory() as temporary:
            plan = Path(temporary).resolve() / "plan.json"
            plan.write_text(json.dumps({**candidate, "images": {name: image.get("platforms") for name, image in images.items()}}))
            derived = ARTIFACT.registry_result(plan, directory)
    except ValueError as error:
        raise Refused(f"The published candidate is incomplete: {error}.") from None
    require(derived == candidate, "The candidate record differs from its registry evidence.")
    return candidate


def tree_digest(root: Path, revision: str) -> str:
    """The digest that release-artifact.py computes for a clean checkout of the commit."""
    entries = [entry.split(b"\t", 1) for entry in git(root, "ls-tree", "-r", "-z", revision).split(b"\0") if entry]
    result = subprocess.run(["git", "cat-file", "--batch"], cwd=root, capture_output=True, check=True, timeout=120,
                            input=b"".join(entry[0].split()[2] + b"\n" for entry in entries))
    files, offset = {}, 0
    for _, name in entries:
        end = result.stdout.index(b"\n", offset)
        size = int(result.stdout[offset:end].split()[2])
        files[name.decode()] = hashlib.sha256(result.stdout[end + 1:end + 1 + size]).hexdigest()
        offset = end + size + 2
    return hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()


def inventory(directory: Path) -> dict[str, object]:
    result = ARTIFACT.object_file(directory / "result.json")
    sbom = ARTIFACT.object_file(directory / "sbom.cdx.json")
    database = ARTIFACT.object_file(directory / "database.json")
    require(sbom.get("bomFormat") == "CycloneDX" and named(sbom.get("components"), "name"), "its SBOM has no component inventory")
    require(named([result], "scanner", "version") and named([database], "UpdatedAt"), "it names no scanner or advisory database")
    return {"scanner": f"{result['scanner']} {result['version']}", "findings": 0,
            "databaseUpdatedAt": database["UpdatedAt"],
            "reportSHA256": result["reportSHA256"], "sbomSHA256": result["sbomSHA256"]}


def image_inventory(directory: Path, component: str, architecture: str, identity: str) -> dict[str, object]:
    """The vulnerability inventory and SBOM of one published platform image, without findings."""
    try:
        ARTIFACT.scan_identity(directory, identity)
        require(SCANS.inspect_report(directory / "vulnerabilities.json", image=identity) == 0, "it lists findings")
        return inventory(directory)
    except (OSError, ValueError, KeyError, Refused) as error:
        raise Refused(f"The {architecture} image scan of {component} is not complete evidence: {error}.") from None


def dependency_inventory(directory: Path, root: Path, revision: str) -> dict[str, object]:
    """The dependency graph of the commit: each lockfile, its scan without findings and the pins without a release."""
    try:
        result = ARTIFACT.object_file(directory / "result.json")
        require(result.get("result") == "passed" and result.get("negativeControlPassed") is True
                and result.get("vulnerabilities") == 0, "the scan did not pass without findings")
        for field, name in (("reportSHA256", "vulnerabilities.json"), ("sbomSHA256", "sbom.cdx.json")):
            require(ARTIFACT.sha(result.get(field)) == ARTIFACT.digest(directory / name), f"{name} changed")
        targets = {relative: kind for relative, kind in SCANS.INPUTS.values()}
        require(SCANS.inspect_report(directory / "vulnerabilities.json", targets) == 0, "it lists findings")
        inputs = result.get("inputs")
        require(isinstance(inputs, dict) and set(inputs) == set(SCANS.INPUTS), "a declared dependency input is missing")
        unreleased = []
        for path, expected in sorted(inputs.items()):
            content = git(root, "show", f"{revision}:{path}")
            require(hashlib.sha256(content).hexdigest() == expected, f"{path} differs from the commit")
            if path.endswith("Package.resolved"):
                unreleased += [{"input": path, "package": pin["identity"], "revision": pin["state"].get("revision")}
                               for pin in json.loads(content)["pins"] if not pin["state"].get("version")]
        return {**inventory(directory), "inputs": inputs, "pinsWithoutRelease": unreleased}
    except (OSError, ValueError, KeyError, Refused) as error:
        raise Refused(f"The dependency scan is not complete evidence: {error}.") from None


def contracts(root: Path, revision: str, validator_identity: str) -> dict[str, object]:
    """The versions of the HTTP contract, the FHIR contract and the database schema at the commit."""
    openapi = git(root, "show", f"{revision}:{OPENAPI}")
    version = re.search(rb"^info:\n(?:  .*\n)*?  version: (\S+)$", openapi, re.MULTILINE)
    require(version, f"{OPENAPI} has no version.")
    manifest = git(root, "show", f"{revision}:{ARTIFACT.VALIDATOR_MANIFEST.as_posix()}")
    require("sha256:" + hashlib.sha256(manifest).hexdigest() == validator_identity,
            "The candidate's validator identity differs from the commit.")
    validator = json.loads(manifest)
    return {
        "openapi": {"version": version[1].decode(), "sha256": hashlib.sha256(openapi).hexdigest()},
        "fhir": {"contractRevision": validator["contractRevision"], "guideVersion": validator["guideSnapshot"]["packageVersion"],
                 "validatorVersion": validator["validatorVersion"], "validatorIdentity": validator_identity},
        # Git tree IDs: two commits with the same IDs have the same schema sources.
        "databaseSchema": {path: git(root, "rev-parse", f"{revision}:{path}").decode().strip() for path in deploy_candidate.SCHEMA_PATHS},
    }


def read_back(registry: deploy_function.Registry, image: dict, revision: str) -> dict[str, dict[str, object]]:
    """The attestations of each scanned platform image, read by digest. The combined index must hold exactly these images."""
    repository = image["repository"]
    registry.verify(repository, image["digest"], revision)
    path = repository.removeprefix(f"{deploy_function.REGISTRY}/")
    query = urllib.parse.urlencode({"scope": f"repository:{path}:pull", "service": deploy_function.REGISTRY})
    token = json.loads(registry.read(f"https://{deploy_function.REGISTRY}/token?{query}"))["token"]
    base = f"https://{deploy_function.REGISTRY}/v2/{path}"

    def manifest(value: str) -> dict:
        return registry.document(f"{base}/manifests/{value}", value, token, deploy_function.MANIFEST_TYPES)

    def blob(value: str) -> dict:
        return registry.document(f"{base}/blobs/{value}", value, token)

    def described(entries: list[dict]) -> list[str]:
        return sorted(json.dumps(entry, sort_keys=True) for entry in entries)

    result: dict[str, dict[str, object]] = {}
    scanned: list[dict] = []
    for architecture, identity in image["platforms"].items():
        name, platform = f"The {architecture} image of {repository}", ("linux", architecture)
        entries = manifest(identity)["manifests"]
        scanned += entries
        runtimes = [entry["digest"] for entry in entries if (entry["platform"].get("os"), entry["platform"].get("architecture")) == platform]
        require(len(runtimes) == 1, f"{name} is not in its index.")
        runtime = runtimes[0]
        config = blob(manifest(runtime)["config"]["digest"])
        require((config.get("os"), config.get("architecture")) == platform, f"{name} was built for another platform.")
        attestations = [entry["digest"] for entry in entries
                        if (entry.get("annotations") or {}).get("vnd.docker.reference.digest") == runtime]
        require(len(attestations) == 1 and len(entries) == 2, f"{name} has no single build attestation.")
        layers = {(layer.get("annotations") or {}).get("in-toto.io/predicate-type"): layer["digest"]
                  for layer in manifest(attestations[0])["layers"]}
        statements = {}
        for label, kind in (("SBOM", SBOM), ("provenance", PROVENANCE)):
            require(kind in layers, f"{name} has no {label}.")
            statement = statements[kind] = blob(layers[kind])
            require(statement.get("predicateType") == kind, f"{name} has a {label} of another type.")
            require({subject["digest"]["sha256"] for subject in statement["subject"]} == {runtime.removeprefix("sha256:")},
                    f"{name} has the {label} of another image.")
        sbom = statements[SBOM].get("predicate")
        require(named([sbom], "spdxVersion") and named(sbom.get("packages"), "name", "SPDXID"), f"{name} has an SBOM without packages.")
        dependencies = statements[PROVENANCE]["predicate"]["buildDefinition"]["resolvedDependencies"]
        require(named(dependencies, "uri") and all(re.fullmatch(r"[0-9a-f]{64}", item["digest"]["sha256"]) for item in dependencies),
                f"{name} has a provenance without build inputs.")
        result[architecture] = {
            "image": runtime, "sbom": layers[SBOM], "provenance": layers[PROVENANCE],
            "buildInputs": sorted(f"{item['uri'].split('?')[0]}@sha256:{item['digest']['sha256']}"
                                  for item in dependencies)}
    require(described(manifest(image["digest"])["manifests"]) == described(scanned),
            f"{repository}@{image['digest']} does not hold exactly the scanned images.")
    return result


def evidence(root: Path, inputs: Path, version: str, environment: str, revision: str,
             tag_verification: dict | None, environment_file: Path, policies: Path | None,
             registry: deploy_function.Registry) -> dict[str, object]:
    """Verify the candidate and return the release evidence. Without a tag verification this is a dry run."""
    require(re.fullmatch(r"[0-9a-f]{40}", revision), "The revision must be a full lowercase commit SHA.")
    environment, prerelease = target(version, environment, tag_verification is None)
    ancestor = subprocess.run(["git", "merge-base", "--is-ancestor", revision, "origin/main"], cwd=root, capture_output=True, check=False)
    require(ancestor.returncode == 0, f"{revision} is not a commit on main.")
    if tag_verification is None:
        require(not git(root, "tag", "--list", version), f"The tag {version} exists; a dry run needs an unused version.")
        tag = None
    else:
        tag = signed_tag(root, version, revision, tag_verification)
    approval_boundary(environment_file, policies, environment, version)

    candidate = published_candidate(inputs / INPUTS[CANDIDATE], revision)
    run = ARTIFACT.object_file(inputs / "run.json")
    require(str(run.get("id")) == candidate["run"] and run.get("head_sha") == revision and run.get("head_branch") == "main"
            and run.get("path") == f".github/workflows/{WORKFLOW}", "The candidate is not from a Build and Test run of this commit on main.")
    require(candidate["attempt"] == "1", "The candidate is from a re-run, and GitHub does not record which attempt was approved.")
    require(candidate["source"]["treeSHA256"] == tree_digest(root, revision), "The candidate was not built from the unchanged commit.")

    images = {}
    for component, image in candidate["images"].items():
        attestations = read_back(registry, image, revision)
        platforms = {architecture: {
            "index": identity, **attestations[architecture],
            "vulnerabilities": image_inventory(inputs / INPUTS[IMAGE_SCANS] / f"{component}-{architecture}",
                                               component, architecture, identity),
        } for architecture, identity in image["platforms"].items()}
        images[component] = {"repository": image["repository"], "digest": image["digest"], "platforms": platforms}
    completed = checks(json.loads((inputs / "jobs.json").read_text()), revision)
    return {
        "schemaVersion": 1, "version": version, "prerelease": prerelease, "environment": environment, "dryRun": tag is None, "tag": tag,
        "source": candidate["source"],
        "candidate": {key: candidate[key] for key in ("run", "attempt", "tag")},
        "publicationApproval": publication_approval(json.loads((inputs / "approvals.json").read_text())),
        "images": images,
        "toolchain": {architecture: sorted({item for image in images.values() for item in image["platforms"][architecture]["buildInputs"]})
                      for architecture in ARTIFACT.ARCHITECTURES},
        "dependencies": dependency_inventory(inputs / INPUTS[DEPENDENCY_SCAN], root, revision),
        "contracts": contracts(root, revision, candidate["validatorIdentity"]),
        "checks": completed,
        "recovery": [RECOVERY_QUERIES[{"name": RECOVERY_CHECK, "conclusion": "success"} in completed["shared"]], *RECOVERY],
    }


def notes(result: dict) -> str:
    """The part of the release notes that precedes GitHub's list of changes."""
    lines = ["## Images", "", "| Image | Digest |", "| --- | --- |",
             *(f"| `{image['repository']}` | `{image['digest']}` |" for image in result["images"].values()), "",
             f"The images are those of candidate `{result['candidate']['tag']}`. `release-evidence.json` records their checks, and "
             "`release-inventories.tar.gz` holds the SBOMs and the dependency and image vulnerability inventories.",
             "", "## Recovery Evidence", "", *(f"- {boundary}" for boundary in result["recovery"])]
    return "\n".join(lines) + "\n"


def api(path: str, *arguments: str) -> bytes:
    return subprocess.run(["gh", "api", f"repos/{os.environ['GITHUB_REPOSITORY']}/{path}", *arguments],
                          stdout=subprocess.PIPE, check=True, timeout=300).stdout


def download(artifact: dict, directory: Path) -> None:
    content = api(f"actions/artifacts/{artifact['id']}/zip")
    require("sha256:" + hashlib.sha256(content).hexdigest() == artifact["digest"], f"The download of {artifact['name']} is damaged.")
    with zipfile.ZipFile(io.BytesIO(content)) as archive:
        archive.extractall(directory)


def collect(revision: str, output: Path) -> None:
    """Download the evidence of the newest Build and Test run of the commit on main that published a candidate."""
    require(re.fullmatch(r"[0-9a-f]{40}", revision), "The revision must be a full lowercase commit SHA.")
    runs = json.loads(api(f"actions/workflows/{WORKFLOW}/runs?branch=main&head_sha={revision}&per_page=100"))["workflow_runs"]
    failures = []
    for run in sorted(runs, key=lambda item: item["id"], reverse=True):
        pages = json.loads(api(f"actions/runs/{run['id']}/artifacts?per_page=100", "--paginate", "--slurp"))
        listed = [artifact for page in pages for artifact in page["artifacts"] if artifact["name"] in INPUTS]
        artifacts = {artifact["name"]: artifact for artifact in listed}
        if CANDIDATE not in artifacts:
            continue
        repeated = (f"run {run['id']} was re-run, and GitHub does not record which attempt was approved; "
                    "start a new run on main with publish set")
        if run["run_attempt"] != 1 or len(artifacts) != len(listed):
            failures.append(repeated)
            continue
        unavailable = [name for name in INPUTS if name not in artifacts or artifacts[name]["expired"]]
        if unavailable:
            failures.append(f"run {run['id']} no longer has {', '.join(unavailable)}")
            continue
        directory = output / str(run["id"])
        download(artifacts[CANDIDATE], directory / INPUTS[CANDIDATE])
        # A manual run on main can publish the candidate of another commit.
        if ARTIFACT.object_file(directory / INPUTS[CANDIDATE] / "candidate.json").get("sourceRevision") != revision:
            failures.append(f"run {run['id']} published another commit")
            continue
        for name in (IMAGE_SCANS, DEPENDENCY_SCAN):
            download(artifacts[name], directory / INPUTS[name])
        pages = json.loads(api(f"actions/runs/{run['id']}/attempts/1/jobs?per_page=100", "--paginate", "--slurp"))
        jobs = [job for page in pages for job in page["jobs"]]
        try:
            checks(jobs, revision)
        except Refused as error:
            failures.append(f"run {run['id']}: {error}")
            continue
        (directory / "run.json").write_text(json.dumps({key: run[key] for key in ("id", "path", "head_sha", "head_branch", "event")}))
        (directory / "jobs.json").write_text(json.dumps(jobs))
        (directory / "approvals.json").write_bytes(api(f"actions/runs/{run['id']}/approvals"))
        # A re-run that started meanwhile can have added its own approval.
        if json.loads(api(f"actions/runs/{run['id']}"))["run_attempt"] != 1:
            failures.append(repeated)
            continue
        directory.rename(output / "inputs")
        print(f"The candidate of {revision} is from run {run['id']}.")
        return
    raise Refused(f"No Build and Test run on main published a complete candidate of {revision}." + "".join(f" {item}." for item in failures))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    commands = parser.add_subparsers(dest="command", required=True)
    download = commands.add_parser("collect")
    download.add_argument("--output", type=Path, required=True, help="empty directory; the evidence is written to inputs/ in it")
    check = commands.add_parser("verify")
    check.add_argument("--inputs", type=Path, required=True)
    check.add_argument("--version", required=True)
    check.add_argument("--environment", default="", help="the target environment; a tag selects it itself")
    check.add_argument("--environment-file", type=Path, required=True, help="GitHub's settings of the target environment")
    check.add_argument("--branch-policies", type=Path, help="the refs that the environment admits")
    check.add_argument("--tag-verification", type=Path, help="GitHub's record of the tag object; without it this is a dry run")
    check.add_argument("--output", type=Path, required=True)
    for command in (download, check):
        command.add_argument("--revision", required=True)
    environment = commands.add_parser("target", help="print the environment that a version deploys to")
    environment.add_argument("--version", required=True)
    args = parser.parse_args()
    try:
        if args.command == "target":
            print(target(args.version, "", False)[0])
        elif args.command == "collect":
            args.output.mkdir(parents=True, exist_ok=True)
            collect(args.revision, args.output.resolve())
        else:
            result = evidence(ROOT, args.inputs.resolve(), args.version, args.environment, args.revision,
                              ARTIFACT.object_file(args.tag_verification.resolve()) if args.tag_verification else None,
                              args.environment_file.resolve(), args.branch_policies.resolve() if args.branch_policies else None,
                              deploy_function.Registry())
            args.output.mkdir(parents=True, exist_ok=True)
            (args.output / "release-evidence.json").write_text(json.dumps(result, indent=2) + "\n")
            (args.output / "release-notes.md").write_text(notes(result))
        return 0
    except (Refused, deploy_function.Refused) as error:
        print(f"Release refused: {error}", file=sys.stderr)
    except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.SubprocessError, urllib.error.URLError, zipfile.BadZipFile) as error:
        print(f"Release refused: the evidence could not be read ({type(error).__name__}: {error}).", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
