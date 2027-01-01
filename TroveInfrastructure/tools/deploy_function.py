# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Deployment function: sets a published commit and its image digests on the AWS root Application.

AWS Lambda runs handler() in the cluster's private subnets with the Python
standard library and the runtime's boto3. The request names a commit and the
four images in the shape of a published candidate's candidate.json:

    {"revision": "<40 hex>",
     "images": {"server": {"repository": "ghcr.io/schmiedmayerlab/trove-server", "digest": "sha256:<64 hex>"},
                "web": {...}, "validator": {...}, "authoring": {...}},
     "validatorIdentity": "sha256:<64 hex>"}

With "confirmOnly": true the function writes nothing: it refuses unless these
digests are the root's source and its last sync and every child are healthy,
as Unfinished while only the sync or the health is missing.
Any other field, repository or format is refused. For each digest the function
reads the image index from GitHub Container Registry anonymously, checks the
digest of every document it reads, and requires the label
org.opencontainers.image.revision of each platform image to name the commit.
It then runs set_aws_revision.deploy() against the Kubernetes API: the merge
patch of the revision and the six annotations, ending a running operation of
another source, and waiting until an operation with the new source has
started. It returns the previous and the new revision.

Its Kubernetes identity may get and patch the root Application and nothing
else. RBAC cannot restrict which fields a patch writes, so Kubernetes.patch()
sends only three bodies and refuses every other: the deployment patch of this
request, the patch that ends a running operation, and the patch that starts a
new sync of this request's revision and annotations after a failed one.
"""

import base64
import hashlib
import json
import os
import re
import ssl
import urllib.error
import urllib.parse
import urllib.request

import set_aws_revision

APPLICATION_PATH = "/apis/argoproj.io/v1alpha1/namespaces/argocd/applications/root-aws"
# The root's source in argocd-apps/aws/root-app.yaml; a restart syncs only this repository and overlay.
ROOT_REPOSITORY = "https://github.com/SchmiedmayerLab/Trove.git"
ROOT_PATH = "TroveInfrastructure/argocd-apps/aws"
REGISTRY = "ghcr.io"
REVISION_LABEL = "org.opencontainers.image.revision"
MANIFEST_TYPES = ", ".join((
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
))
# The platform the cluster's nodes run; the index must contain it.
NODE_PLATFORM = ("linux", "amd64")
MAX_DOCUMENT = 4 * 1024 * 1024
TIMEOUT = 30
# The invocation is synchronous, and the runner's network drops a connection
# that stays idle for about four minutes, so the function waits at most this
# long for the sync to start. Its timeout in terraform/aws leaves room for the
# registry checks.
WAIT_SECONDS = 150


class Refused(Exception):
    """The request is not deployed; the message says why."""


class Unfinished(Refused):
    """The root has these digests, but their sync has not completed. deploy_candidate.py asks again."""


def request_values(event: object) -> tuple[str, dict[str, str], dict[str, str], str]:
    """The revision, the digests and repositories by annotation name, and the validator identity of a request."""
    if (not isinstance(event, dict) or set(event) - {"confirmOnly"} != {"revision", "images", "validatorIdentity"}
            or event.get("confirmOnly", True) is not True):
        raise Refused("The request has exactly the fields revision, images and validatorIdentity, and confirmOnly only as true.")
    validator_identity = event["validatorIdentity"]
    if not isinstance(validator_identity, str):
        raise Refused("The validator identity is not a string.")
    try:
        set_aws_revision.identity(validator_identity)
    except Exception as error:
        raise Refused(f"The validator identity: {error}.") from None
    revision = event["revision"]
    if not isinstance(revision, str) or re.fullmatch(r"[0-9a-f]{40}", revision) is None:
        raise Refused("The revision is a full 40-character lowercase commit hash.")
    images = event["images"]
    components = {component: name for name, (component, _) in set_aws_revision.CANDIDATE.items()}
    if not isinstance(images, dict) or set(images) != set(components):
        raise Refused(f"The images are exactly {', '.join(sorted(components))}.")
    digests, repositories = {}, {}
    for component, name in components.items():
        image = images[component]
        repository = set_aws_revision.CANDIDATE[name][1]
        if not isinstance(image, dict) or set(image) != {"repository", "digest"}:
            raise Refused(f"The {component} image has exactly the fields repository and digest.")
        if image["repository"] != repository:
            raise Refused(f"The {component} image is published as {repository}.")
        value = image["digest"]
        if not isinstance(value, str):
            raise Refused(f"The {component} digest is not a string.")
        try:
            digests[name] = set_aws_revision.digest(value)
        except Exception as error:
            raise Refused(f"The {component} digest: {error}.") from None
        repositories[name] = repository
    return revision, digests, repositories, validator_identity


def sha256(content: bytes) -> str:
    return "sha256:" + hashlib.sha256(content).hexdigest()


def descriptor_digest(descriptor: object) -> str:
    value = descriptor.get("digest") if isinstance(descriptor, dict) else None
    if not isinstance(value, str) or re.fullmatch(r"sha256:[0-9a-f]{64}", value) is None:
        raise Refused("A descriptor in the registry has no sha256 digest.")
    return value


class HTTPSRedirects(urllib.request.HTTPRedirectHandler):
    """Follows a redirect, such as a blob's to its storage URL, only to HTTPS."""

    def redirect_request(self, request, response, code, message, headers, url):
        if urllib.parse.urlsplit(url).scheme != "https":
            raise Refused(f"{request.full_url} redirects to a URL that is not HTTPS.")
        return super().redirect_request(request, response, code, message, headers, url)


class Registry:
    """Anonymous reads from GitHub Container Registry."""

    def __init__(self, opener: urllib.request.OpenerDirector | None = None):
        self.opener = opener or urllib.request.build_opener(HTTPSRedirects())

    def read(self, url: str, token: str | None = None, accept: str | None = None) -> bytes:
        request = urllib.request.Request(url, headers={"Accept": accept} if accept else {})
        if token:
            # Not sent along a redirect, such as a blob's redirect to its storage URL.
            request.add_unredirected_header("Authorization", f"Bearer {token}")
        with self.opener.open(request, timeout=TIMEOUT) as response:
            content = response.read(MAX_DOCUMENT + 1)
        if len(content) > MAX_DOCUMENT:
            raise Refused(f"{url} returned more than {MAX_DOCUMENT} bytes.")
        return content

    def document(self, url: str, digest: str, token: str, accept: str | None = None) -> dict:
        """The JSON document with this digest, after checking that its bytes have it."""
        try:
            content = self.read(url, token, accept)
        except urllib.error.HTTPError as error:
            error.close()
            raise Refused(f"{url} is not published or not public (HTTP {error.code}).") from None
        if sha256(content) != digest:
            raise Refused(f"{url} returned content with another digest.")
        value = json.loads(content)
        if not isinstance(value, dict):
            raise Refused(f"{url} is not a JSON object.")
        return value

    def verify(self, repository: str, digest: str, revision: str) -> None:
        """Require the index to exist and every platform image in it to carry the revision label."""
        path = repository.removeprefix(f"{REGISTRY}/")
        query = urllib.parse.urlencode({"scope": f"repository:{path}:pull", "service": REGISTRY})
        try:
            token = json.loads(self.read(f"https://{REGISTRY}/token?{query}"))["token"]
        except (urllib.error.HTTPError, KeyError, TypeError, ValueError):
            raise Refused(f"{repository} cannot be read anonymously.") from None
        base = f"https://{REGISTRY}/v2/{path}"
        index = self.document(f"{base}/manifests/{digest}", digest, token, MANIFEST_TYPES)
        if not isinstance(index.get("manifests"), list):
            raise Refused(f"{repository}@{digest} is not a multi-platform image index.")
        # Build attestations are listed with the platform unknown/unknown; every other entry is checked.
        platforms = []
        for entry in index["manifests"]:
            if not isinstance(entry, dict) or not isinstance(entry.get("platform"), dict):
                raise Refused(f"{repository}@{digest} lists an image without a platform.")
            if entry["platform"].get("os") != "unknown":
                platforms.append(entry)
        if NODE_PLATFORM not in {(entry["platform"].get("os"), entry["platform"].get("architecture")) for entry in platforms}:
            raise Refused(f"{repository}@{digest} has no {'/'.join(NODE_PLATFORM)} image.")
        for entry in platforms:
            platform = f"{entry['platform'].get('os')}/{entry['platform'].get('architecture')}"
            manifest_digest = descriptor_digest(entry)
            manifest = self.document(f"{base}/manifests/{manifest_digest}", manifest_digest, token, MANIFEST_TYPES)
            config_digest = descriptor_digest(manifest.get("config"))
            config = self.document(f"{base}/blobs/{config_digest}", config_digest, token)
            labels = (config.get("config") or {}).get("Labels") or {}
            if labels.get(REVISION_LABEL) != revision:
                raise Refused(f"The {platform} image of {repository}@{digest} has {REVISION_LABEL} "
                              f"{labels.get(REVISION_LABEL)!r}, not {revision}.")
        print(f"{repository}@{digest}: {len(platforms)} platform images built from {revision}.")


def is_termination(body: object) -> bool:
    """Whether the body is exactly the patch that ends a running operation."""
    return (isinstance(body, dict) and set(body) == {"metadata", "status"}
            and isinstance(body["metadata"], dict) and set(body["metadata"]) == {"resourceVersion"}
            and isinstance(body["metadata"]["resourceVersion"], str)
            and body == set_aws_revision.terminate(body["metadata"]["resourceVersion"]))


def is_restart(body: object, deployment: dict) -> bool:
    """Whether the body is exactly a restart patch of set_aws_revision.restart() for this deployment's source."""
    if not isinstance(body, dict) or set(body) != {"metadata", "operation"}:
        return False
    metadata, operation = body["metadata"], body["operation"]
    if not isinstance(metadata, dict) or set(metadata) != {"resourceVersion"} or not isinstance(metadata["resourceVersion"], str):
        return False
    if not isinstance(operation, dict) or set(operation) != {"sync", "initiatedBy", "retry"}:
        return False
    sync = operation["sync"]
    if (not isinstance(sync, dict) or set(sync) != {"source", "prune", "syncOptions"} or sync["prune"] is not True
            or not isinstance(sync["syncOptions"], list) or not all(isinstance(item, str) for item in sync["syncOptions"])
            or operation["initiatedBy"] != {"username": set_aws_revision.FIELD_MANAGER}
            or not isinstance(operation["retry"], dict)):
        return False
    # The source is the root's spec; its revision and annotations must be this deployment's.
    source, wanted = sync["source"], deployment["spec"]["source"]
    annotations = ((source.get("kustomize") or {}).get("commonAnnotations") or {}) if isinstance(source, dict) else {}
    return (isinstance(source, dict) and source.get("repoURL") == ROOT_REPOSITORY and source.get("path") == ROOT_PATH
            and source.get("targetRevision") == wanted["targetRevision"]
            and annotations == wanted["kustomize"]["commonAnnotations"])


class Kubernetes:
    """GET and merge PATCH of the root Application, limited to the fields a deployment writes."""

    def __init__(self, endpoint: str, opener: urllib.request.OpenerDirector, token, deployment: dict):
        if not endpoint.startswith("https://"):
            raise Refused("The Kubernetes API endpoint is not an HTTPS URL.")
        self.url = endpoint.rstrip("/") + APPLICATION_PATH
        self.opener = opener
        self.token = token
        self.deployment = deployment

    def send(self, method: str, url: str, body: dict | None = None) -> dict:
        data = None if body is None else json.dumps(body).encode()
        request = urllib.request.Request(url, data=data, method=method, headers={
            "Accept": "application/json", **({"Content-Type": "application/merge-patch+json"} if data else {})})
        request.add_unredirected_header("Authorization", f"Bearer {self.token()}")
        try:
            with self.opener.open(request, timeout=TIMEOUT) as response:
                content = response.read(MAX_DOCUMENT + 1)
            if len(content) > MAX_DOCUMENT:
                raise RuntimeError(f"Kubernetes API {method} returned more than {MAX_DOCUMENT} bytes")
            return json.loads(content)
        except urllib.error.HTTPError as error:
            try:
                message = json.loads(error.read()).get("message", "")
            except (ValueError, AttributeError):
                message = ""
            if error.code == 409:
                raise set_aws_revision.Conflict(f"conflict: {message}") from None
            raise RuntimeError(f"Kubernetes API {method} answered {error.code}: {message}") from None

    def get(self) -> dict:
        return self.send("GET", self.url)

    def patch(self, body: dict) -> None:
        if body != self.deployment and not is_termination(body) and not is_restart(body, self.deployment):
            raise Refused("Only the revision, the six annotations, the end of a running operation and a new sync "
                          "of this deployment are written.")
        query = urllib.parse.urlencode({"fieldManager": set_aws_revision.FIELD_MANAGER})
        self.send("PATCH", f"{self.url}?{query}", body)


def cluster_token(cluster: str, region: str) -> str:
    """A Kubernetes token for the function's role, made like `aws eks get-token` from a presigned STS call.

    Presigning needs no network access; the Kubernetes API checks the token with STS.
    """
    import boto3  # Part of the Lambda runtime; the tests replace this function.

    client = boto3.session.Session().client("sts", region_name=region,
                                            endpoint_url=f"https://sts.{region}.amazonaws.com")

    def add_cluster_header(request, **_):
        request.headers["x-k8s-aws-id"] = cluster

    client.meta.events.register("before-sign.sts.GetCallerIdentity", add_cluster_header)
    url = client.generate_presigned_url("get_caller_identity", Params={}, ExpiresIn=60, HttpMethod="GET")
    return "k8s-aws-v1." + base64.urlsafe_b64encode(url.encode()).decode().rstrip("=")


def kubernetes_opener(certificate: str) -> urllib.request.OpenerDirector:
    """HTTPS that trusts only the cluster's certificate authority."""
    context = ssl.create_default_context(cadata=base64.b64decode(certificate).decode())
    return urllib.request.build_opener(urllib.request.HTTPSHandler(context=context))


def confirm(application: dict, deployment: dict) -> None:
    """Refuse unless the root's source is this deployment, its last sync succeeded at its revision and every child is synced and healthy.

    The release workflow and the recording of a deployment in setup_aws_environment.py both use this check."""
    source, wanted = application["spec"]["source"], deployment["spec"]["source"]
    if (source.get("targetRevision") != wanted["targetRevision"]
            or (source.get("kustomize") or {}).get("commonAnnotations") != wanted["kustomize"]["commonAnnotations"]):
        raise Refused("The environment runs this commit with other image digests. Replace them with the operator command under "
                      "Revision and Image Digests in TroveInfrastructure/AWS.md, verify the environment and run the deployment again.")
    set_aws_revision.require_not_held(application)
    status = application.get("status") or {}
    compared = ((status.get("sync") or {}).get("comparedTo") or {}).get("source")
    # The root's health includes its children, by the Application health rule in bootstrap/helm-values/base.yaml.
    # Like that rule, this accepts a status only for the source it describes.
    if (application.get("operation") or not set_aws_revision.uses_spec(application)
            or set_aws_revision.without_empty(compared) != set_aws_revision.without_empty(source)
            or (status.get("sync") or {}).get("revision") != wanted["targetRevision"]
            or [(status.get(field) or {}).get(key) for field, key in (("operationState", "phase"), ("sync", "status"), ("health", "status"))]
            != ["Succeeded", "Synced", "Healthy"]):
        raise Unfinished("The environment has not completed the sync of these image digests. Run the deployment again once "
                         "root-aws and its children are synced and healthy.")


def deploy(event: object, registry: Registry, kubernetes_for) -> dict:
    revision, digests, repositories, validator_identity = request_values(event)
    for name in set_aws_revision.DIGESTS:
        registry.verify(repositories[name], digests[name], revision)
    deployment = set_aws_revision.patch(revision, digests, validator_identity)
    root = kubernetes_for(deployment)
    if event.get("confirmOnly"):
        confirm(root.get(), deployment)
        return {"previousRevision": revision, "revision": revision}
    previous = set_aws_revision.deploy(root, revision, digests, validator_identity, WAIT_SECONDS)
    return {"previousRevision": previous, "revision": revision}


def handler(event, context):
    cluster, region = os.environ["CLUSTER_NAME"], os.environ["AWS_REGION"]
    opener = kubernetes_opener(os.environ["CLUSTER_CERTIFICATE"])
    return deploy(event, Registry(), lambda deployment: Kubernetes(
        os.environ["CLUSTER_ENDPOINT"], opener, lambda: cluster_token(cluster, region), deployment))
