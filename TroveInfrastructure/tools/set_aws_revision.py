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
   .status.operationState.syncResult.source. Argo CD drops empty values when
   it copies the source, so both sides are compared without them.
3. If .operation exists, .status.operationState.phase is Running and its
   source is known and differs from .spec.source: merge-patch
   status.operationState.phase to Terminating, with metadata.resourceVersion
   from that GET so a concurrent change fails with a conflict and is retried.
   The Application CRD has no status subresource, so this is a patch of the
   Application itself.
4. Poll until an operation of .spec.source runs or has succeeded. Argo CD's
   automated sync starts one after a patch, because the source differs from
   the last sync result. It does not retry a failed or errored operation of
   the same source; for one, merge-patch .operation with a sync of
   .spec.source and the root's retry policy, with metadata.resourceVersion,
   as `argocd app sync` does.

Children hold their own operations. A child Application that reads this
repository (label troveplatform.org/revision-source in single or multiple)
and whose sync waits on a resource that stays unhealthy keeps its old source
after the root has given it the new revision. Once the root's sync has
started, the command therefore waits until the root has written the new
revision into each such child's spec, then ends a child's running operation
whose pinned revision of this repository differs, with the same guarded
Terminating patch, and reports per child what it did. It leaves an operation
alone whose source is unknown or already names the new revision. Argo CD then
starts the child's sync of the new revision by itself: a terminated operation
ends as Failed, and automated sync retries only an attempt of the same
revision and source, while the child's revision and source now differ.

The deployment function may only get and patch root-aws. An automatic
deployment therefore relies on the six-hour sync limit in the Argo CD values
for a stale child, and this command is the way to repair a stuck child
sooner.
"""

import argparse
import json
import re
import subprocess
import sys
import time

APPLICATION = ("application", "root-aws", "--namespace", "argocd")
REPOSITORY = "https://github.com/SchmiedmayerLab/Trove.git"
CHILDREN = "troveplatform.org/revision-source in (single,multiple)"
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
        return candidate_values(json.load(file))


def candidate_values(evidence: dict) -> tuple[str, dict[str, str], str]:
    """Validate the candidate identity from an already read publication record."""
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


def without_empty(value):
    """Drop empty values recursively, as Argo CD's serialization of a copied source does."""
    if isinstance(value, dict):
        value = {key: without_empty(item) for key, item in value.items()}
        return {key: item for key, item in value.items() if item not in (None, "", False, {}, [])}
    if isinstance(value, list):
        return [without_empty(item) for item in value]
    return value


def operation_source(application: dict) -> dict | None:
    """Source of the running operation, or of the last one once it has finished; None when unknown."""
    state = application.get("status", {}).get("operationState") or {}
    operation = application.get("operation") or state.get("operation") or {}
    source = (operation.get("sync") or {}).get("source") or (state.get("syncResult") or {}).get("source")
    return without_empty(source) if source else None


def uses_spec(application: dict) -> bool:
    """Whether the running or last operation uses the spec's source, and its revision when it names one."""
    state = application.get("status", {}).get("operationState") or {}
    operation = application.get("operation") or state.get("operation") or {}
    revision = (operation.get("sync") or {}).get("revision")
    if revision and revision != application["spec"]["source"].get("targetRevision"):
        return False
    return operation_source(application) == without_empty(application["spec"]["source"])


class Held(RuntimeError):
    """A restore holds automated sync of root-aws off until it opens the environment."""


def require_not_held(application: dict) -> None:
    automated = (application.get("spec", {}).get("syncPolicy") or {}).get("automated") or {}
    if automated.get("enabled") is False:
        raise Held("Automated sync of root-aws is held off by a restore until it opens; "
                   "no revision is deployed and no sync is started.")


def restart(application: dict) -> dict:
    """The merge patch that starts a sync of the spec's source after a failed one, as argocd app sync does."""
    policy = application["spec"].get("syncPolicy") or {}
    sync = {"source": application["spec"]["source"], "prune": True, "syncOptions": policy.get("syncOptions", [])}
    operation = {"sync": sync, "initiatedBy": {"username": FIELD_MANAGER}, "retry": policy.get("retry", {})}
    return {"metadata": {"resourceVersion": application["metadata"]["resourceVersion"]}, "operation": operation}


def terminate_stale_operation(root) -> bool:
    """End a running operation whose source differs from the spec, as argocd app terminate-op does."""
    for _ in range(10):
        application = root.get()
        state = application.get("status", {}).get("operationState") or {}
        if not application.get("operation") or state.get("phase") != "Running":
            return False
        if operation_source(application) is None or uses_spec(application):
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


def wait_for_operation(root, revision: str, wait_seconds: float, require_approved=lambda application: None) -> None:
    """Wait until an operation of the spec's source runs or has succeeded.

    Ends stale operations meanwhile and starts one new sync after a failed
    sync of the same source, which Argo CD does not retry. require_approved
    refuses an Application that no sync may start for.
    """
    deadline = time.monotonic() + wait_seconds
    restarted = False
    while True:
        application = root.get()
        require_approved(application)
        phase = (application.get("status", {}).get("operationState") or {}).get("phase")
        if uses_spec(application):
            if application.get("operation") or phase in ("Running", "Succeeded"):
                print(f"Argo CD started a sync of {revision} with these digests and validator identity.")
                return
            if phase in ("Failed", "Error") and not restarted:
                require_not_held(application)
                try:
                    root.patch(restart(application))
                except Conflict:
                    continue
                restarted = True
                print("Started a new sync after the failed sync of this source.")
                continue
        if time.monotonic() >= deadline:
            raise RuntimeError(f"No sync of {revision} started within {wait_seconds:g} seconds; "
                               "check kubectl get application root-aws -n argocd.")
        time.sleep(5)
        terminate_stale_operation(root)


def deploy(root, revision: str, digests: dict[str, str], validator_identity: str, wait_seconds: float) -> str | None:
    """Patch the revision and annotations, end a stale operation and wait for the new one; return the previous revision."""
    body = patch(revision, digests, validator_identity)
    current = root.get()
    require_not_held(current)
    previous = current["spec"]["source"].get("targetRevision")
    root.patch(body)
    print(f"root-aws revision: {previous} -> {revision}")
    if terminate_stale_operation(root):
        print("Terminated the running operation of the previous source.")
    wait_for_operation(root, revision, wait_seconds)
    return previous


# Operator command only. The child handling below lists and patches other
# Applications through kubectl; deploy() never calls it, so the deployment
# function, whose identity may only get and patch root-aws, cannot reach it.


def repository_revisions(source_or_sources) -> list[str] | None:
    """Target revisions of the sources that read this repository, or None when no source is known."""
    if not source_or_sources:
        return None
    sources = source_or_sources if isinstance(source_or_sources, list) else [source_or_sources]
    return [source.get("targetRevision") for source in sources if source.get("repoURL") == REPOSITORY]


def pinned_revisions(child: dict) -> list[str] | None:
    """Revisions of this repository that the child's running operation uses, or None when unknown."""
    state = child.get("status", {}).get("operationState") or {}
    sync = (child.get("operation") or {}).get("sync") or {}
    result = state.get("syncResult") or {}
    return (repository_revisions(sync.get("sources") or sync.get("source"))
            or repository_revisions(result.get("sources") or result.get("source")))


def end_stale_children(revision: str, deadline: float) -> bool:
    """End running child operations of an older revision once the root has updated the child; report each."""
    outcomes: dict[str, str] = {}
    while True:
        children = json.loads(kubectl("get", "applications", "--namespace", "argocd", "--selector", CHILDREN,
                                      "--output", "json"))["items"]
        waiting = []
        for child in children:
            name = child["metadata"]["name"]
            if name in outcomes:
                continue
            spec = repository_revisions(child["spec"].get("sources") or child["spec"].get("source"))
            if spec != [revision] * len(spec or [None]):
                waiting.append(name)
                continue
            state = child.get("status", {}).get("operationState") or {}
            pinned = pinned_revisions(child)
            if not child.get("operation") or state.get("phase") != "Running":
                outcomes[name] = "no running operation"
            elif pinned is None:
                outcomes[name] = "left alone: the running operation names no source"
            elif pinned == [revision] * len(pinned):
                outcomes[name] = f"left alone: the running operation uses {revision}"
            else:
                body = terminate(child["metadata"]["resourceVersion"])
                try:
                    kubectl("patch", "application", name, "--namespace", "argocd", "--type", "merge",
                            f"--field-manager={FIELD_MANAGER}", "--patch", json.dumps(body))
                    outcomes[name] = f"ended the running operation of {', '.join(pinned)}; Argo CD syncs {revision}"
                except RuntimeError as error:
                    if "conflict" not in str(error).lower() and "modified" not in str(error).lower():
                        raise
                    waiting.append(name)
        if not waiting or time.monotonic() >= deadline:
            for name, outcome in sorted(outcomes.items()):
                print(f"{name}: {outcome}")
            for name in sorted(waiting):
                print(f"{name}: the root has not yet given it {revision}")
            return not waiting
        time.sleep(5)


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
    deadline = time.monotonic() + arguments.wait_seconds
    deploy(Kubectl(), revision, digests, validator_identity, arguments.wait_seconds)
    # Only the operator command repairs stale child operations; see end_stale_children().
    if not end_stale_children(revision, deadline):
        sys.exit(f"Not every child received {revision} within {arguments.wait_seconds} seconds; "
                 "run the command again or check kubectl get applications -n argocd.")


if __name__ == "__main__":
    try:
        main()
    except RuntimeError as error:
        sys.exit(f"Failed: {error}")
