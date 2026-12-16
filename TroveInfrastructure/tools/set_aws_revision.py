# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Set the deployed commit and image digests on the AWS root Application.

Patches only the root's spec.source.targetRevision and the six
troveplatform.org annotations in spec.source.kustomize.commonAnnotations:
the commit, the four image digests and the FHIR validator identity.
OpenTofu never writes these fields. Run it with cluster administration, for
example through aws/account/kubectl-operator.sh, with the publication
evidence of a candidate:

    ./kubectl-operator.sh KUBECONFIG python3 ../../tools/set_aws_revision.py \\
      --candidate Trove-Published-Candidate/candidate.json

or with --revision, the four --*-digest options and --fhir-validator-identity
in its place.

An automated sync keeps a copy of the source it started with, revision and
annotations included, and while it runs Argo CD does not start a sync of a
changed spec. After the patch, the command therefore ends a running operation
whose source differs from the patched spec, the way `argocd app terminate-op`
does, and waits until an operation with the patched source has started. The
deployment function (deploy_function.py) runs deploy() below with its own
client for the same calls:

1. Merge-patch spec.source.targetRevision and the six annotations.
2. GET the Application. The source an operation uses is .operation.sync.source
   while it runs (Argo CD copies spec.source into it for an automated sync),
   then .status.operationState.operation.sync.source or, failing that,
   .status.operationState.syncResult.source.
3. If .operation exists, .status.operationState.phase is Running and its
   source differs from .spec.source: merge-patch status.operationState.phase
   to Terminating, with metadata.resourceVersion from that GET so a concurrent
   change fails with a conflict and is retried. The Application CRD has no
   status subresource, so this is a patch of the Application itself.
4. Poll until the source of the current or last operation equals .spec.source.
   Argo CD's automated sync retries a terminated revision only when the
   source differs from the last sync result, which a patch always makes true.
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
    if re.fullmatch(r"sha256:[0-9a-f]{64}", value) is None:
        raise argparse.ArgumentTypeError("expected an image digest sha256:<64 lowercase hex digits>")
    if value == "sha256:" + "0" * 64:
        raise argparse.ArgumentTypeError("the all-zero placeholder digest of the overlay is refused")
    return value


def identity(value: str) -> str:
    if re.fullmatch(r"sha256:[0-9a-f]{64}", value) is None:
        raise argparse.ArgumentTypeError("expected a validator identity sha256:<64 lowercase hex digits>")
    if value == "sha256:" + "0" * 64:
        raise argparse.ArgumentTypeError("the all-zero placeholder identity of the overlay is refused")
    return value


def candidate(path: str) -> tuple[str, dict[str, str], str]:
    """Read the revision, the four index digests and the validator identity from a published candidate's candidate.json."""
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
    # The SHA-256 of the validator manifest that the image was built from (scripts/release-artifact.py).
    return revision, digests, identity(str(evidence.get("validatorIdentity")))


def patch(revision: str, digests: dict[str, str], validator_identity: str) -> dict:
    """The merge patch: the revision and the six annotations, nothing else."""
    if set(digests) != set(DIGESTS):
        raise ValueError("expected exactly the four image digests")
    annotations = {"troveplatform.org/revision": revision}
    annotations.update({f"troveplatform.org/{name}-digest": digests[name] for name in DIGESTS})
    annotations["troveplatform.org/fhir-validator-identity"] = validator_identity
    return {"spec": {"source": {"targetRevision": revision, "kustomize": {"commonAnnotations": annotations}}}}


class Conflict(RuntimeError):
    """The Application changed since it was read."""


def kubectl(*arguments: str) -> str:
    result = subprocess.run(["kubectl", *arguments], capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"kubectl {arguments[0]} failed: {result.stderr.strip()}")
    return result.stdout


class Kubectl:
    """The root Application through kubectl. The deployment function has its own client with get and patch."""

    def get(self) -> dict:
        return json.loads(kubectl("get", *APPLICATION, "--output", "json"))

    def patch(self, body: dict) -> None:
        try:
            kubectl("patch", *APPLICATION, "--type", "merge", f"--field-manager={FIELD_MANAGER}",
                    "--patch", json.dumps(body))
        except RuntimeError as error:
            if "conflict" in str(error).lower() or "modified" in str(error).lower():
                raise Conflict(str(error)) from error
            raise


def operation_source(application: dict) -> dict | None:
    """Source of the running operation, or of the last one once it has finished."""
    if application.get("operation"):
        return (application["operation"].get("sync") or {}).get("source")
    state = application.get("status", {}).get("operationState") or {}
    return ((state.get("operation") or {}).get("sync") or {}).get("source") or (state.get("syncResult") or {}).get("source")


def terminate_stale_operation(root) -> bool:
    """End a running operation whose source differs from the spec, as argocd app terminate-op does."""
    for _ in range(10):
        application = root.get()
        state = application.get("status", {}).get("operationState") or {}
        if not application.get("operation") or state.get("phase") != "Running":
            return False
        if operation_source(application) == application["spec"]["source"]:
            return False
        try:
            root.patch(terminate(application["metadata"]["resourceVersion"]))
            return True
        except Conflict:
            continue
    raise RuntimeError("could not terminate the running operation: too many conflicts")


def terminate(resource_version: str) -> dict:
    """The merge patch that ends the running operation of the Application at this resource version."""
    return {"metadata": {"resourceVersion": resource_version}, "status": {"operationState": {"phase": "Terminating"}}}


def wait_for_operation(root, revision: str, wait_seconds: float) -> None:
    """Wait until an operation with the spec's source has started, ending stale operations meanwhile."""
    deadline = time.monotonic() + wait_seconds
    while True:
        application = root.get()
        if operation_source(application) == application["spec"]["source"]:
            print(f"Argo CD started a sync of {revision} with these digests and validator identity.")
            return
        if time.monotonic() >= deadline:
            raise RuntimeError(f"No sync of {revision} started within {wait_seconds:g} seconds; "
                               "check kubectl get application root-aws -n argocd.")
        time.sleep(5)
        terminate_stale_operation(root)


def deploy(root, revision: str, digests: dict[str, str], validator_identity: str, wait_seconds: float) -> str | None:
    """Patch the revision and annotations, end a stale operation and wait for the new one; return the previous revision."""
    body = patch(revision, digests, validator_identity)
    previous = root.get()["spec"]["source"].get("targetRevision")
    root.patch(body)
    print(f"root-aws revision: {previous} -> {revision}")
    if terminate_stale_operation(root):
        print("Terminated the running operation of the previous source.")
    wait_for_operation(root, revision, wait_seconds)
    return previous


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--candidate", help="candidate.json from a published candidate's Trove-Published-Candidate artifact")
    parser.add_argument("--revision", type=commit)
    for name in DIGESTS:
        parser.add_argument(f"--{name}-digest", type=digest)
    parser.add_argument("--fhir-validator-identity", type=identity,
                        help="sha256: and the SHA-256 of validator/manifest.json at the revision")
    parser.add_argument("--dry-run", action="store_true", help="print the patch without applying it")
    parser.add_argument("--wait-seconds", type=int, default=300,
                        help="how long to wait for a sync of the new revision to start (default 300)")
    arguments = parser.parse_args()
    explicit = [arguments.revision] + [getattr(arguments, f"{name.replace('-', '_')}_digest") for name in DIGESTS]
    explicit.append(arguments.fhir_validator_identity)
    if arguments.candidate:
        if any(value is not None for value in explicit):
            parser.error("give either --candidate or the revision, the four digests and the validator identity")
        try:
            revision, digests, validator_identity = candidate(arguments.candidate)
        except (OSError, ValueError, argparse.ArgumentTypeError) as error:
            parser.error(str(error))
    elif all(value is not None for value in explicit):
        revision, digests, validator_identity = explicit[0], dict(zip(DIGESTS, explicit[1:-1])), explicit[-1]
    else:
        parser.error("give --candidate, or --revision, all four digests and --fhir-validator-identity")
    if arguments.dry_run:
        print(json.dumps(patch(revision, digests, validator_identity), indent=2))
        return
    deploy(Kubectl(), revision, digests, validator_identity, arguments.wait_seconds)


if __name__ == "__main__":
    try:
        main()
    except RuntimeError as error:
        sys.exit(f"Failed: {error}")
