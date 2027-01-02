# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Verify observed Pod images offline against a reviewed publication and raw OCI bytes."""

import argparse
import hashlib
import json
import re

import set_aws_revision as revision


INDEX = "application/vnd.oci.image.index.v1+json"
MANIFEST = "application/vnd.oci.image.manifest.v1+json"
CONFIG = "application/vnd.oci.image.config.v1+json"
ARCHES = ("amd64", "arm64")
TARGETS = {
    "trove-server": {"trove-server-container": "server", "document-extractor": "document-extractor"},
    "trove-web": {"trove-web-container": "web"},
    "trove-fhir-validator": {"fhir-validator": "fhir-validator"},
}
INIT_TARGETS = {"trove-server": {"trust-bundle": "server"}}
FIRST_USE = {"first-use": {"publish-certificate": "server"}}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unique(pairs):
    require(len(dict(pairs)) == len(pairs), "Duplicate JSON field.")
    return dict(pairs)


def invalid_constant(_):
    raise ValueError("Invalid JSON number.")


def document(raw, digest, *, schema=True):
    require(isinstance(raw, bytes) and hashlib.sha256(raw).hexdigest() == digest, "Evidence SHA-256 differs.")
    value = json.loads(raw.decode("utf-8"), object_pairs_hook=unique, parse_constant=invalid_constant)
    require(isinstance(value, dict) and (not schema or type(value["schemaVersion"]) is int), "Invalid evidence schema.")
    return value


def oci(blobs, digest, media, size=None):
    raw = blobs[revision.digest(digest)]
    value = document(raw, digest.removeprefix("sha256:"))
    require(value["schemaVersion"] == 2 and value["mediaType"] == media
            and (size is None or len(raw) == size), "Invalid OCI object or descriptor size.")
    return value


def descriptor(item, media):
    annotations = item.get("annotations", {})
    require(item["mediaType"] == media and type(item["size"]) is int and item["size"] > 0
            and isinstance(annotations, dict) and all(isinstance(v, str) for v in annotations.values()),
            "Invalid OCI descriptor.")
    return revision.digest(item["digest"])


def runtime_descriptors(image, blobs):
    platforms = image["platforms"]
    combined = oci(blobs, image["digest"], INDEX)["manifests"]
    require(isinstance(combined, list) and len(combined) == 4, "Invalid combined index.")
    remaining = [json.dumps(item, sort_keys=True) for item in combined]
    runtimes = {}
    for arch in ARCHES:
        entries = oci(blobs, platforms[arch], INDEX)["manifests"]
        require(isinstance(entries, list) and len(entries) == 2, "Invalid platform index.")
        for entry in entries:
            descriptor(entry, MANIFEST)
            encoded = json.dumps(entry, sort_keys=True)
            require(remaining.count(encoded) == 1, "Platform descriptor missing or ambiguous in combined index.")
            remaining.remove(encoded)
        runtime, = [item for item in entries if item["platform"]["os"] == "linux"
                    and item["platform"]["architecture"] == arch]
        attestation, = [item for item in entries if item is not runtime]
        annotations = attestation["annotations"]
        require(attestation["platform"] == {"os": "unknown", "architecture": "unknown"}
                and annotations["vnd.docker.reference.type"] == "attestation-manifest"
                and annotations["vnd.docker.reference.digest"] == runtime["digest"]
                and "vnd.docker.reference.type" not in runtime.get("annotations", {}),
                "Invalid runtime attestation.")
        runtimes[arch] = runtime
    require(len({item["digest"] for item in combined}) == 4, "Repeated OCI manifest digest.")
    return runtimes


def runtime_identity(runtime, blobs, arch):
    digest = runtime["digest"]
    manifest = oci(blobs, digest, MANIFEST, runtime["size"])
    config = descriptor(manifest["config"], CONFIG)
    config_bytes = blobs[config]
    image_config = document(config_bytes, config.removeprefix("sha256:"), schema=False)
    require(len(config_bytes) == manifest["config"]["size"] and image_config["os"] == "linux" and
            image_config["architecture"] == arch, "Runtime image config does not match the verified platform.")
    require(isinstance(manifest["layers"], list) and config != digest, "Invalid runtime manifest.")
    for layer in manifest["layers"]:
        require(layer["mediaType"] in {"application/vnd.oci.image.layer.v1.tar" + suffix
                                       for suffix in ("", "+gzip", "+zstd")}, "Invalid runtime layer.")
        descriptor(layer, layer["mediaType"])
    return digest, config


def image_identities(repository, index, manifest, config=None):
    """The imageID values that a container of the pinned image reports, each with the digest that it names.

    containerd names the reference that the Pod pins, which is the index. Its verified bytes name the runtime of the
    Node's platform. Other runtimes name that manifest or its configuration.
    """
    identities = {prefix + value: value for value in (manifest, config) if value for prefix in ("", "docker://", "containerd://")}
    identities.update({f"{repository}@{manifest}": manifest, f"docker-pullable://{repository}@{manifest}": manifest,
                       f"{repository}@{index}": index})
    return identities


def verify_container(pod, name, repository, image, runtime, *, first_use, init=False):
    spec, = [c for c in pod["spec"]["initContainers" if init else "containers"] if c["name"] == name]
    status, = [c for c in pod["status"]["initContainerStatuses" if init else "containerStatuses"] if c["name"] == name]
    require(spec["image"] == f"{repository}@{image['digest']}", f"{name} spec differs from candidate.")
    state = status["state"]
    if first_use or init:
        require(pod["status"]["phase"] == ("Succeeded" if first_use else "Running") and set(state) == {"terminated"}
                and type(state["terminated"]["exitCode"]) is int and state["terminated"]["exitCode"] == 0
                and type(status["restartCount"]) is int and status["restartCount"] == 0 and not status.get("lastState"),
                f"{name} did not terminate successfully with a consistent execution history.")
    else:
        require(pod["status"]["phase"] == "Running" and status["ready"] is True
                and set(state) == {"running"} and isinstance(state["running"], dict), f"{name} is not running.")
    require(status["imageID"] in image_identities(repository, image["digest"], *runtime), f"{name} imageID differs from the selected runtime.")


def verify_runtime_images(candidate_bytes, candidate_sha256, blobs, pods, node_architectures, *, first_use=False):
    """Return the verified revision or raise ValueError. Supply the reviewed bare SHA-256,
    digest-keyed raw blobs, all selected Pods grouped by deployment (or first-use),
    and trusted Linux Node name to architecture observations. Caller verifies rollout
    coverage, Pod ownership and Job authorization independently.
    """
    try:
        candidate = document(candidate_bytes, candidate_sha256)
        source, _, _ = revision.candidate_values(candidate)
        run, attempt = candidate["run"], candidate["attempt"]
        require(isinstance(candidate["sourceRevision"], str) and re.fullmatch("[1-9][0-9]*", run)
                and re.fullmatch("[1-9][0-9]*", attempt) and candidate["tag"] == f"sha-{source}-{run}-{attempt}",
                "Invalid publication identity.")
        for image in candidate["images"].values():
            platforms = image["platforms"]
            require(isinstance(platforms, dict) and set(platforms) == set(ARCHES), "Missing candidate platform.")
            for digest in platforms.values():
                revision.digest(digest)
        targets = FIRST_USE if first_use else TARGETS
        require(type(first_use) is bool and set(pods) == set(targets), "Unexpected workload selection.")
        observed = {}
        for component in {component for containers in targets.values() for component in containers.values()}:
            key, repository = revision.CANDIDATE[component]
            image = candidate["images"][key]
            runtimes = runtime_descriptors(image, blobs)
            observed[component] = (repository, image, {arch: runtime_identity(runtimes[arch], blobs, arch) for arch in ARCHES})
        for workload, containers in targets.items():
            selected = pods[workload]
            require(isinstance(selected, list) and selected, "Missing workload Pods.")
            if first_use:
                require(len(selected) == 1 and len(selected[0]["spec"]["containers"]) == 1
                        and len(selected[0]["status"]["containerStatuses"]) == 1, "Ambiguous publisher Pod.")
            for pod in selected:
                node = pod["spec"]["nodeName"]
                require(isinstance(node, str) and node and not pod["metadata"].get("deletionTimestamp"),
                        "Missing assigned node or terminating Pod.")
                arch = node_architectures[node]
                init_containers = INIT_TARGETS.get(workload, {})
                for field, expected in (("containers", containers), ("initContainers", init_containers),
                                        ("ephemeralContainers", {})):
                    for container in pod["spec"].get(field, []):
                        if container["name"] in expected:
                            continue
                        # The validator also has a separately pinned TLS proxy.
                        require(workload == "trove-fhir-validator" and field == "containers"
                                and container["name"] == "tls-proxy"
                                and re.fullmatch(r"docker.io/ghostunnel/ghostunnel:[^@]+@sha256:[0-9a-f]{64}",
                                                 container["image"]), "Unexpected runtime container.")
                for name, component in containers.items():
                    repository, image, runtimes = observed[component]
                    verify_container(pod, name, repository, image, runtimes[arch], first_use=first_use)
                for name, component in init_containers.items():
                    repository, image, runtimes = observed[component]
                    verify_container(pod, name, repository, image, runtimes[arch], first_use=False, init=True)
        return source
    except (argparse.ArgumentTypeError, AttributeError, IndexError, KeyError, TypeError, RecursionError) as error:
        raise ValueError("Invalid or incomplete runtime image evidence.") from error
