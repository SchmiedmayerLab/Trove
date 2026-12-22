#!/usr/bin/env python3
# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Prepare one named, digest-preserving OCI archive for the disposable kind node."""

import hashlib
import io
import json
import re
import sys
import tarfile

OCI_MANIFEST = "application/vnd.oci.image.manifest.v1+json"
OCI_INDEX = "application/vnd.oci.image.index.v1+json"
SHA256 = r"sha256:[0-9a-f]{64}"


def prepare(source_path, output_path, repository, pin, architecture, candidate=False):
    if not re.fullmatch(r"(?:ghcr\.io|docker\.io)/[a-z0-9._/-]+", repository):
        raise ValueError("expected a fully qualified repository")
    if not re.fullmatch(SHA256, pin):
        raise ValueError("expected a full SHA-256 image pin")
    if architecture not in ("amd64", "arm64"):
        raise ValueError("unsupported architecture")

    with tarfile.open(source_path, "r:") as source:
        files = {}
        for entry in source:
            if entry.name in files:
                raise ValueError(f"duplicate archive member: {entry.name}")
            files[entry.name] = entry

        def read_file(name):
            entry = files[name]
            if not entry.isfile():
                raise ValueError(f"archive member is not a regular file: {name}")
            return source.extractfile(entry)

        def checked_blob(descriptor):
            digest = descriptor["digest"]
            if not re.fullmatch(SHA256, digest):
                raise ValueError("invalid blob digest")
            name = "blobs/sha256/" + digest.removeprefix("sha256:")
            stream = read_file(name)
            if files[name].size != descriptor["size"] or hashlib.file_digest(stream, "sha256").hexdigest() != digest[7:]:
                raise ValueError(f"blob bytes differ from descriptor: {digest}")
            stream.seek(0)
            return name, stream

        if json.load(read_file("oci-layout"))["imageLayoutVersion"] != "1.0.0":
            raise ValueError("expected OCI image layout 1.0.0")
        index = json.load(read_file("index.json"))
        matches = [d for d in index["manifests"] if d["digest"] == pin]
        if index["schemaVersion"] != 2 or len(matches) != 1:
            raise ValueError("expected exactly one direct descriptor for the pinned image")
        descriptor = matches[0]
        if candidate:
            if descriptor["mediaType"] != OCI_INDEX:
                raise ValueError("candidate must retain the provenance-bearing OCI index")
            build_index = json.load(checked_blob(descriptor)[1])
            if build_index["schemaVersion"] != 2:
                raise ValueError("invalid BuildKit index")
            children = build_index["manifests"]
            runtime = [item for item in children if
                       (item.get("platform", {}).get("os"), item.get("platform", {}).get("architecture"))
                       == ("linux", architecture)]
            if len(runtime) != 1 or len(children) < 2:
                raise ValueError("expected one native runtime and its build attestations")
            descriptor = runtime[0]
            predicates = set()
            for proof in children:
                if proof is descriptor:
                    continue
                annotations = proof.get("annotations", {})
                if (proof["mediaType"] != OCI_MANIFEST
                        or annotations.get("vnd.docker.reference.type") != "attestation-manifest"
                        or annotations.get("vnd.docker.reference.digest") != descriptor["digest"]):
                    raise ValueError("attestation is not bound to the tested runtime")
                attestation = json.load(checked_blob(proof)[1])
                checked_blob(attestation["config"])
                for layer in attestation["layers"]:
                    if layer["mediaType"] != "application/vnd.in-toto+json":
                        raise ValueError("unexpected attestation media type")
                    statement = json.load(checked_blob(layer)[1])
                    if not any(subject.get("digest", {}).get("sha256") == descriptor["digest"][7:]
                               for subject in statement["subject"]):
                        raise ValueError("attestation statement targets another runtime")
                    predicates.add(statement["predicateType"])
            if "https://spdx.dev/Document" not in predicates or predicates.isdisjoint({
                "https://slsa.dev/provenance/v0.2", "https://slsa.dev/provenance/v1"
            }):
                raise ValueError("candidate requires SBOM and provenance")
        if descriptor["mediaType"] != OCI_MANIFEST:
            raise ValueError("expected an OCI runtime manifest")
        runtime_digest = descriptor["digest"]
        reference = f"{repository}@{runtime_digest}"
        _, manifest_stream = checked_blob(descriptor)
        manifest = json.load(manifest_stream)
        _, config_stream = checked_blob(manifest["config"])
        config = json.load(config_stream)
        if (config.get("os"), config.get("architecture")) != ("linux", architecture):
            raise ValueError(f"pinned image is not linux/{architecture}")

        named = {
            "schemaVersion": 2,
            "mediaType": OCI_INDEX,
            "manifests": [{
                "mediaType": OCI_MANIFEST,
                "digest": runtime_digest,
                "size": descriptor["size"],
                "platform": {"os": "linux", "architecture": architecture},
                "annotations": {"io.containerd.image.name": reference},
            }],
        }
        with tarfile.open(output_path, "x") as output:
            for name, document in (("oci-layout", {"imageLayoutVersion": "1.0.0"}), ("index.json", named)):
                body = json.dumps(document, separators=(",", ":")).encode()
                entry = tarfile.TarInfo(name)
                entry.size = len(body)
                output.addfile(entry, io.BytesIO(body))
            seen = set()
            for item in (descriptor, manifest["config"], *manifest["layers"]):
                name, stream = checked_blob(item)
                if name not in seen:
                    output.addfile(files[name], stream)
                    seen.add(name)
        return runtime_digest, manifest["config"]["digest"]


if __name__ == "__main__":
    if len(sys.argv) not in (6, 7) or (len(sys.argv) == 7 and sys.argv[6] != "--candidate"):
        sys.exit("usage: name-oci-import.py SOURCE.tar OUTPUT.tar REPOSITORY SHA256 ARCH [--candidate]")
    try:
        print(*prepare(*sys.argv[1:6], candidate=len(sys.argv) == 7))
    except (ValueError, KeyError, OSError, tarfile.TarError) as error:
        sys.exit(f"Cannot prepare named OCI archive: {error}")
