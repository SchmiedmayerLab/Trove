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

An automated sync keeps the source it started with, and while it runs Argo CD
does not start a sync of a changed spec. After the patch, the command therefore
ends a running operation of the root that uses another revision, the way
`argocd app terminate-op` does, and waits until a sync of the new revision has
started. The deployment function performs the same calls:

1. GET the Application; note .operation.sync.revision and
   .status.operationState.phase.
2. Merge-patch spec.source.targetRevision and the five annotations.
3. If .operation exists, the phase is Running and .operation.sync.revision is
   not the new revision: merge-patch status.operationState.phase to
   Terminating, with metadata.resourceVersion from a fresh GET so a concurrent
   change fails with a conflict and is retried. The Application CRD has no
   status subresource, so this is a patch of the Application itself.
4. Poll the Application until .operation.sync.revision or
   .status.operationState.operation.sync.revision is the new revision.
"""

import argparse
import json
import re
import subprocess
import sys
import time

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


def kubectl(*arguments: str) -> str:
    result = subprocess.run(["kubectl", *arguments], capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"kubectl {arguments[0]} failed: {result.stderr.strip()}")
    return result.stdout


def root() -> dict:
    return json.loads(kubectl("get", *APPLICATION, "--output", "json"))


def operation_revision(application: dict) -> str | None:
    """Revision of the current operation, or of the last one once it has finished."""
    for operation in (application.get("operation"), application.get("status", {}).get("operationState", {}).get("operation")):
        revision = (operation or {}).get("sync", {}).get("revision")
        if revision:
            return revision
    return None


def terminate_stale_operation(revision: str) -> bool:
    """End a running operation that syncs another revision, as argocd app terminate-op does."""
    for _ in range(10):
        application = root()
        state = application.get("status", {}).get("operationState") or {}
        operation = application.get("operation")
        if not operation or state.get("phase") != "Running":
            return False
        if (operation.get("sync") or {}).get("revision") == revision:
            return False
        body = {"metadata": {"resourceVersion": application["metadata"]["resourceVersion"]},
                "status": {"operationState": {"phase": "Terminating"}}}
        try:
            kubectl("patch", *APPLICATION, "--type", "merge", f"--field-manager={FIELD_MANAGER}",
                    "--patch", json.dumps(body))
            return True
        except RuntimeError as error:
            if "conflict" not in str(error).lower() and "modified" not in str(error).lower():
                raise
    raise RuntimeError("could not terminate the running operation: too many conflicts")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--candidate", help="candidate.json from a published candidate's Trove-Published-Candidate artifact")
    parser.add_argument("--revision", type=commit)
    for name in DIGESTS:
        parser.add_argument(f"--{name}-digest", type=digest)
    parser.add_argument("--dry-run", action="store_true", help="print the patch without applying it")
    parser.add_argument("--wait-seconds", type=int, default=300,
                        help="how long to wait for a sync of the new revision to start (default 300)")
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
    previous = root()["spec"]["source"].get("targetRevision")
    kubectl("patch", *APPLICATION, "--type", "merge", f"--field-manager={FIELD_MANAGER}", "--patch", json.dumps(body))
    print(f"root-aws revision: {previous} -> {revision}")
    if terminate_stale_operation(revision):
        print("Terminated the running operation of the previous revision.")
    deadline = time.monotonic() + arguments.wait_seconds
    while True:
        if operation_revision(root()) == revision:
            print(f"Argo CD started a sync of {revision}.")
            return
        if time.monotonic() >= deadline:
            sys.exit(f"No sync of {revision} started within {arguments.wait_seconds} seconds; "
                     "check kubectl get application root-aws -n argocd.")
        time.sleep(5)
        terminate_stale_operation(revision)


if __name__ == "__main__":
    try:
        main()
    except RuntimeError as error:
        sys.exit(f"Failed: {error}")
