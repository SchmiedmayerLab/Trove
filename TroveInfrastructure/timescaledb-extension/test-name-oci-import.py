# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Offline controls for preparing an exact OCI image for kind."""

import hashlib
import io
import json
from pathlib import Path
import runpy
import tarfile
import tempfile
import unittest

helpers = runpy.run_path(str(Path(__file__).with_name("name-oci-import.py")))
prepare = helpers["prepare"]
INDEX = helpers["OCI_INDEX"]
MANIFEST = helpers["OCI_MANIFEST"]
REPOSITORY = "ghcr.io/schmiedmayerlab/trove-timescaledb-oss"


class ImageArchiveTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.original = Path(tmp.name) / "image.tar"
        self.output = Path(tmp.name) / "named.tar"
        self.blobs = {}

    def descriptor(self, media_type, document):
        body = document if isinstance(document, bytes) else json.dumps(document).encode()
        digest = hashlib.sha256(body).hexdigest()
        self.blobs[f"blobs/sha256/{digest}"] = body
        return {"size": len(body), "digest": f"sha256:{digest}", "mediaType": media_type}

    def runtime(self, arch):
        config = self.descriptor("application/vnd.oci.image.config.v1+json", {"os": "linux", "architecture": arch})
        layer = self.descriptor("application/vnd.oci.image.layer.v1.tar", b"synthetic layer")
        manifest = self.descriptor(MANIFEST, {"schemaVersion": 2, "config": config, "layers": [layer]})
        manifest["platform"] = {"os": "linux", "architecture": arch}
        return manifest, config, layer

    def candidate(self, runtime, *, with_sbom=True, correct_subject=True):
        digest = runtime["digest"]
        predicates = ["https://slsa.dev/provenance/v1"]
        if with_sbom:
            predicates.append("https://spdx.dev/Document")
        layers = [self.descriptor("application/vnd.in-toto+json", {
            "predicateType": kind,
            "subject": [{"digest": {"sha256": digest[7:] if correct_subject else "0" * 64}}],
        }) for kind in predicates]
        config = self.descriptor("application/vnd.oci.empty.v1+json", {})
        attestation = self.descriptor(MANIFEST, {"schemaVersion": 2, "config": config, "layers": layers})
        attestation["annotations"] = {
            "vnd.docker.reference.type": "attestation-manifest",
            "vnd.docker.reference.digest": digest,
        }
        return self.descriptor(INDEX, {"schemaVersion": 2, "manifests": [runtime, attestation]})

    def archive(self, *descriptors):
        self.blobs.update({
            "oci-layout": b'{"imageLayoutVersion":"1.0.0"}',
            "index.json": json.dumps({"schemaVersion": 2, "manifests": descriptors}).encode(),
        })
        with tarfile.open(self.original, "w") as archive:
            for name, body in self.blobs.items():
                member = tarfile.TarInfo(name)
                member.size = len(body)
                archive.addfile(member, io.BytesIO(body))

    def assert_archive(self, runtime, config):
        with tarfile.open(self.output) as archive:
            descriptor, = json.load(archive.extractfile("index.json"))["manifests"]
            self.assertEqual(descriptor["annotations"], {
                "io.containerd.image.name": f"{REPOSITORY}@{runtime['digest']}",
            })
            self.assertEqual(descriptor["digest"], runtime["digest"])
            for item in (runtime, config):
                name = "blobs/sha256/" + item["digest"][7:]
                self.assertEqual(archive.extractfile(name).read(), self.blobs[name])

    def test_unnamed_operand(self):
        runtime, config, _ = self.runtime("arm64")
        runtime["annotations"] = {"containerd.io/distribution.source.ghcr.io": "cloudnative-pg"}
        self.archive(runtime)
        self.assertEqual(prepare(self.original, self.output, REPOSITORY, runtime["digest"], "arm64"),
                         (runtime["digest"], config["digest"]))
        self.assert_archive(runtime, config)

    def test_native_candidate_with_attestations(self):
        runtime, config, _ = self.runtime("amd64")
        index = self.candidate(runtime)
        self.archive(index)
        self.assertEqual(prepare(self.original, self.output, REPOSITORY, index["digest"], "amd64", candidate=True),
                         (runtime["digest"], config["digest"]))
        self.assert_archive(runtime, config)

    def test_wrong_platform_and_missing_pin(self):
        runtime, _, _ = self.runtime("arm64")
        self.archive(runtime)
        with self.assertRaisesRegex(ValueError, "not linux/amd64"):
            prepare(self.original, self.output, REPOSITORY, runtime["digest"], "amd64")
        with self.assertRaisesRegex(ValueError, "pinned image"):
            prepare(self.original, self.output, REPOSITORY, "sha256:" + "0" * 64, "arm64")

    def test_wrong_or_missing_attestation(self):
        runtime, _, _ = self.runtime("arm64")
        missing = self.candidate(runtime, with_sbom=False)
        wrong = self.candidate(runtime, correct_subject=False)
        self.archive(missing, wrong)
        with self.assertRaisesRegex(ValueError, "SBOM and provenance"):
            prepare(self.original, self.output, REPOSITORY, missing["digest"], "arm64", candidate=True)
        with self.assertRaisesRegex(ValueError, "another runtime"):
            prepare(self.original, self.output, REPOSITORY, wrong["digest"], "arm64", candidate=True)

    def test_modified_layer(self):
        runtime, _, layer = self.runtime("arm64")
        self.blobs["blobs/sha256/" + layer["digest"][7:]] = b"changed content"
        self.archive(runtime)
        with self.assertRaisesRegex(ValueError, "blob bytes differ"):
            prepare(self.original, self.output, REPOSITORY, runtime["digest"], "arm64")


if __name__ == "__main__":
    unittest.main(verbosity=2)
