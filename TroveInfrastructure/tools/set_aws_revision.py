# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Set the deployed commit and image digests on the AWS root Application.

Patches only the root's spec.source.targetRevision and the five
troveplatform.org annotations in spec.source.kustomize.commonAnnotations.
OpenTofu never writes these fields. Run it with cluster administration, for
example through aws/account/kubectl-operator.sh, with the publication
evidence of a candidate:

    ./kubectl-operator.sh KUBECONFIG python3 ../../tools/set_aws_revision.py \\
      --candidate Trove-Published-Candidate/candidate.json

or with --revision and the four --*-digest options in its place.
"""

import argparse
import json
import re
import subprocess
import sys

APPLICATION = ("application", "root-aws", "--namespace", "argocd")
FIELD_MANAGER = "trove-deployment"
DIGESTS = ("server", "web", "fhir-validator", "document-extractor")
# Components and repositories of the publication evidence (scripts/release-artifact.py).
CANDIDATE = {
    "server": ("server", "ghcr.io/schmiedmayerlab/trove-server"),
    "web": ("web", "ghcr.io/schmiedmayerlab/trove-web"),
    "fhir-validator": ("validator", "ghcr.io/schmiedmayerlab/trove-fhir-validator"),
    "document-extractor": ("authoring", "ghcr.io/schmiedmayerlab/trove-authoring-worker"),
}


def commit(value: str) -> str:
    if re.fullmatch(r"[0-9a-f]{40}", value) is None:
        raise argparse.ArgumentTypeError("expected a full 40-character lowercase commit hash")
    return value


def digest(value: str) -> str:
    if re.fullmatch(r"sha256:[0-9a-f]{64}", value) is None or value == "sha256:" + "0" * 64:
        raise argparse.ArgumentTypeError("expected an image digest sha256:<64 lowercase hex digits>")
    return value


def candidate(path: str) -> tuple[str, dict[str, str]]:
    """Read the revision and the four index digests from a published candidate's candidate.json."""
    with open(path) as file:
        evidence = json.load(file)
    if not isinstance(evidence, dict) or evidence.get("schemaVersion") != 1 or not isinstance(evidence.get("images"), dict):
        raise ValueError("expected candidate.json of a published candidate")
    if set(evidence["images"]) != {component for component, _ in CANDIDATE.values()}:
        raise ValueError("the candidate does not name exactly the four images")
    revision = commit(str(evidence.get("sourceRevision")))
    digests = {}
    for name, (component, repository) in CANDIDATE.items():
        image = evidence["images"][component]
        if not isinstance(image, dict) or image.get("repository") != repository:
            raise ValueError(f"the candidate's {component} image is not {repository}")
        digests[name] = digest(str(image.get("digest")))
    return revision, digests


def patch(revision: str, digests: dict[str, str]) -> dict:
    """The merge patch: the revision and the five annotations, nothing else."""
    if set(digests) != set(DIGESTS):
        raise ValueError("expected exactly the four image digests")
    annotations = {"troveplatform.org/revision": revision}
    annotations.update({f"troveplatform.org/{name}-digest": digests[name] for name in DIGESTS})
    return {"spec": {"source": {"targetRevision": revision, "kustomize": {"commonAnnotations": annotations}}}}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--candidate", help="candidate.json from a published candidate's Trove-Published-Candidate artifact")
    parser.add_argument("--revision", type=commit)
    for name in DIGESTS:
        parser.add_argument(f"--{name}-digest", type=digest)
    parser.add_argument("--dry-run", action="store_true", help="print the patch without applying it")
    arguments = parser.parse_args()
    explicit = [arguments.revision] + [getattr(arguments, f"{name.replace('-', '_')}_digest") for name in DIGESTS]
    if arguments.candidate:
        if any(value is not None for value in explicit):
            parser.error("give either --candidate or the revision and the four digests")
        try:
            revision, digests = candidate(arguments.candidate)
        except (OSError, ValueError, argparse.ArgumentTypeError) as error:
            parser.error(str(error))
    elif all(value is not None for value in explicit):
        revision, digests = explicit[0], dict(zip(DIGESTS, explicit[1:]))
    else:
        parser.error("give --candidate, or --revision and all four digests")
    body = patch(revision, digests)
    if arguments.dry_run:
        print(json.dumps(body, indent=2))
        return
    previous = subprocess.run(
        ["kubectl", "get", *APPLICATION, "--output", "jsonpath={.spec.source.targetRevision}"],
        capture_output=True, text=True, check=True,
    ).stdout
    subprocess.run(
        ["kubectl", "patch", *APPLICATION, "--type", "merge", f"--field-manager={FIELD_MANAGER}",
         "--patch", json.dumps(body)],
        check=True,
    )
    print(f"root-aws revision: {previous} -> {revision}")


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        sys.exit(f"Failed: {error}")
