# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Synthetic OCI records and Pod snapshots only."""

from copy import deepcopy
import hashlib
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import runtime_images as images


def sha(raw):
    return hashlib.sha256(raw).hexdigest()


def digest(raw):
    return "sha256:" + sha(raw)


class RuntimeImages(unittest.TestCase):
    def store(self, value):
        raw = json.dumps(value).encode()
        self.blobs[digest(raw)] = raw
        return {"mediaType": value["mediaType"], "digest": digest(raw), "size": len(raw)}

    def index(self, entries):
        return self.store({"schemaVersion": 2, "mediaType": images.INDEX, "manifests": entries})["digest"]

    def build(self, mutate=lambda runtime, proof, manifest: None, mutate_config=lambda config: None):
        self.blobs, self.ids, self.pods = {}, {}, {}
        self.nodes = {"one": "amd64", "two": "arm64"}
        self.candidate = {"schemaVersion": 1, "sourceRevision": "a" * 40, "run": "42", "attempt": "2",
                          "tag": "sha-" + "a" * 40 + "-42-2", "validatorIdentity": digest(b"validator"), "images": {}}
        for workload, targets in images.TARGETS.items():
            spec = {"nodeName": "one", "containers": []}
            status = {"phase": "Running", "containerStatuses": []}
            self.pods[workload] = [{"metadata": {}, "spec": spec, "status": status}]
            for name, component in targets.items():
                key, repo = images.revision.CANDIDATE[component]
                platforms, combined = {}, []
                for arch in ("amd64", "arm64"):
                    config_value = {"os": "linux", "architecture": arch, "config": {"Labels": {"component": key}}}
                    mutate_config(config_value)
                    config_bytes = json.dumps(config_value).encode()
                    config = digest(config_bytes)
                    self.blobs[config] = config_bytes
                    manifest = {"schemaVersion": 2, "mediaType": images.MANIFEST, "layers": [],
                                "config": {"mediaType": images.CONFIG, "digest": config, "size": len(config_bytes)}}
                    runtime = {"platform": {"os": "linux", "architecture": arch}}
                    proof = {"platform": {"os": "unknown", "architecture": "unknown"}, "size": 32,
                             "digest": digest(config.encode()), "mediaType": images.MANIFEST,
                             "annotations": {"vnd.docker.reference.type": "attestation-manifest"}}
                    mutate(runtime, proof, manifest)
                    runtime.update(self.store(manifest))
                    proof["annotations"].setdefault("vnd.docker.reference.digest", runtime["digest"])
                    self.ids[component, arch] = runtime["digest"], config
                    platforms[arch] = self.index([runtime, proof])
                    combined.extend([proof, runtime])
                index = self.index(combined[::-1])
                self.candidate["images"][key] = {"repository": repo, "digest": index, "platforms": platforms}
                spec["containers"].append({"name": name, "image": repo + "@" + index})
                status["containerStatuses"].append({"name": name, "state": {"running": {}}, "ready": True,
                                                     "imageID": f"{repo}@{index}"})
            if workload == "trove-server":
                server = self.candidate["images"]["server"]
                spec["initContainers"] = [{"name": "trust-bundle", "image": f"{server['repository']}@{server['digest']}"}]
                status["initContainerStatuses"] = [{"name": "trust-bundle", "state": {"terminated": {"exitCode": 0}},
                                                     "restartCount": 0, "imageID": f"{server['repository']}@{server['digest']}"}]

    def setUp(self):
        self.build()

    def verify(self, **options):
        raw = json.dumps(self.candidate).encode()
        return images.verify_runtime_images(raw, sha(raw), self.blobs, self.pods, self.nodes, **options)

    def test_each_container_and_replica(self):
        for workload, targets in images.TARGETS.items():
            pod = deepcopy(self.pods[workload][0])
            self.pods[workload].append(pod)
            pod["spec"]["nodeName"] = "two"
            for status in pod["status"]["containerStatuses"]:
                status["imageID"] = "containerd://" + self.ids[targets[status["name"]], "arm64"][1]
            if workload == "trove-server":
                pod["status"]["initContainerStatuses"][0]["imageID"] = self.ids["server", "arm64"][1]
        self.assertEqual(self.verify(), "a" * 40)
        for workload, targets in images.TARGETS.items():
            pod = self.pods[workload][-1]
            for spec, status in zip(pod["spec"]["containers"], pod["status"]["containerStatuses"]):
                component = targets[spec["name"]]
                repo, index = spec["image"].split("@")
                manifest, config = self.ids[component, "arm64"]
                for value in (spec["image"], repo + "@" + manifest, "docker-pullable://" + repo + "@" + manifest,
                              "docker://" + config, config):
                    status["imageID"] = value
                    self.verify()
                for value in (index, "containerd://" + index, "docker-pullable://" + repo + "@" + index, "other@" + index,
                              repo + ":latest@" + index, repo + "@" + digest(b"old"), "", digest(b"old"), self.ids[component, "amd64"][0],
                              "other@" + manifest, "docker://containerd://" + config, repo + "@" + config):
                    with self.subTest(component=component, value=value), self.assertRaises(ValueError):
                        status["imageID"] = value
                        self.verify()
                status["imageID"] = manifest
                for value in (repo + ":latest", "other@" + index, repo + "@" + manifest):
                    spec["image"] = value
                    with self.assertRaises(ValueError):
                        self.verify()
                spec["image"] = repo + "@" + index

    def test_first_use(self):
        pod = self.pods["trove-server"][0]
        pod["spec"]["containers"] = [dict(pod["spec"]["containers"][0], name="publish-certificate")]
        pod["spec"].pop("initContainers")
        result = {"name": "publish-certificate", "restartCount": 0, "state": {"terminated": {"exitCode": 0}},
                  "imageID": self.ids["server", "amd64"][1]}
        pod["status"] = {"phase": "Succeeded", "containerStatuses": [result]}
        self.pods = {"first-use": [pod]}
        self.verify(first_use=True)
        result["lastState"] = {"terminated": {"exitCode": 0}}
        with self.assertRaises(ValueError):
            self.verify(first_use=True)
        result.pop("lastState")
        with self.assertRaises(ValueError):
            self.verify()
        result["imageID"] = self.ids["server", "arm64"][1]
        with self.assertRaises(ValueError):
            self.verify(first_use=True)

    def test_raw_bytes(self):
        image = self.candidate["images"]["server"]
        for key in (image["digest"], *image["platforms"].values(), *self.ids["server", "amd64"],
                    *self.ids["server", "arm64"]):
            original = self.blobs[key]
            self.blobs[key] += b" "
            with self.assertRaises(ValueError):
                self.verify()
            self.blobs[key] = original
        missing = self.ids["server", "arm64"][0]
        original = self.blobs.pop(missing)
        with self.assertRaises(ValueError):
            self.verify()
        self.blobs[missing] = original
        raw = json.dumps(self.candidate).encode()
        with self.assertRaises(ValueError):
            images.verify_runtime_images(raw, sha(raw + b" "), self.blobs, self.pods, self.nodes)
        duplicate = b'{"schemaVersion": 1,' + raw[1:]
        with self.assertRaises(ValueError):
            images.verify_runtime_images(duplicate, sha(duplicate), self.blobs, self.pods, self.nodes)

    def test_authenticated_but_invalid_metadata(self):
        for change in (
            lambda r, p, m: r["platform"].update(architecture="other"),
            lambda r, p, m: p.update(platform=r["platform"]),
            lambda r, p, m: p["annotations"].update({"vnd.docker.reference.digest": digest(b"wrong")}),
            lambda r, p, m: p.update(size=True),
            lambda r, p, m: m.update(schemaVersion=2.0),
            lambda r, p, m: m.update(layers=[{}]),
            lambda r, p, m: m["config"].update(digest="sha256:" + "0" * 64),
            lambda r, p, m: m["config"].update(mediaType=images.MANIFEST),
        ):
            self.build(change)
            with self.assertRaises(ValueError):
                self.verify()
        for change in (lambda config: config.update(architecture="unknown"), lambda config: config.update(os="windows")):
            self.build(mutate_config=change)
            with self.assertRaises(ValueError):
                self.verify()

    def test_requires_the_verified_successful_server_init_container(self):
        for change in (lambda pod: pod["spec"]["initContainers"][0].update(image="wrong"),
                       lambda pod: pod["status"]["initContainerStatuses"].clear(),
                       lambda pod: pod["status"]["initContainerStatuses"][0].update(imageID=digest(b"old")),
                       lambda pod: pod["status"]["initContainerStatuses"][0].update(state={"terminated": {"exitCode": 1}}),
                       lambda pod: pod["status"]["initContainerStatuses"][0].update(restartCount=1)):
            self.build()
            change(self.pods["trove-server"][0])
            with self.assertRaises(ValueError):
                self.verify()

    def test_rejects_additional_containers_in_all_collections(self):
        for field in ("containers", "initContainers", "ephemeralContainers"):
            self.build()
            pod = self.pods["trove-server"][0]
            pod["spec"].setdefault(field, []).append({"name": "unexpected", "image":
                "ghcr.io/schmiedmayerlab/trove-server@" + digest(b"old")})
            with self.assertRaisesRegex(ValueError, "Unexpected runtime container"):
                self.verify()
        self.build()
        proxy = {"name": "tls-proxy", "image": "docker.io/ghostunnel/ghostunnel:v1.12.0-distroless@" + digest(b"proxy")}
        pod = self.pods["trove-fhir-validator"][0]
        pod["spec"]["containers"].append(proxy)
        self.verify()
        proxy["image"] = "ghcr.io/schmiedmayerlab/trove-server@" + digest(b"old")
        with self.assertRaisesRegex(ValueError, "Unexpected runtime container"):
            self.verify()

    def test_disconnected_indexes(self):
        image = self.candidate["images"]["server"]
        entries = json.loads(self.blobs[image["platforms"]["amd64"]])["manifests"]
        entries[0]["size"] += 1
        image["platforms"]["amd64"] = self.index(entries)
        with self.assertRaises(ValueError):
            self.verify()

    def test_wrong_size_in_both_indexes(self):
        image = self.candidate["images"]["server"]
        for parent, key in ((image, "digest"), (image["platforms"], "amd64")):
            entries = json.loads(self.blobs[parent[key]])["manifests"]
            for item in entries:
                if item["digest"] == self.ids["server", "amd64"][0]:
                    item["size"] += 1
            parent[key] = self.index(entries)
        self.pods["trove-server"][0]["spec"]["containers"][0]["image"] = image["repository"] + "@" + image["digest"]
        with self.assertRaisesRegex(ValueError, "descriptor size"):
            self.verify()

    def test_missing_or_stale_observations(self):
        for change in (
            lambda pod, statuses: statuses.clear(),
            lambda pod, statuses: statuses.extend(statuses[:]),
            lambda pod, statuses: statuses[0].pop("imageID"),
            lambda pod, statuses: statuses[0].update(state={"waiting": {}}),
            lambda pod, statuses: statuses[0].update(ready=False),
            lambda pod, statuses: pod["metadata"].update(deletionTimestamp="now"),
            lambda pod, statuses: pod["spec"].update(nodeName="unobserved"),
            lambda pod, statuses: (self.nodes.update(one="arm64"), statuses[0].update(imageID=self.ids["web", "amd64"][0])),
            lambda pod, statuses: statuses[0].update(imageID=self.candidate["images"]["server"]["repository"] + "@" +
                                                     self.candidate["images"]["server"]["digest"]),
            lambda pod, statuses: self.pods.pop("trove-web"),
            lambda pod, statuses: self.candidate["images"]["web"].update(repository="other"),
            lambda pod, statuses: self.candidate["images"]["web"]["platforms"].pop("arm64"),
        ):
            self.build()
            pod = self.pods["trove-web"][0]
            change(pod, pod["status"]["containerStatuses"])
            with self.assertRaises(ValueError):
                self.verify()
