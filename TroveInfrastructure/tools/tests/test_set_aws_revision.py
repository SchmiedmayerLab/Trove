# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Run the revision command against a local stand-in for kubectl."""

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "tools/set_aws_revision.py"
REVISION = "0123456789abcdef0123456789abcdef01234567"
DIGESTS = {name: f"sha256:{digit * 64}" for name, digit in
           (("server", "1"), ("web", "2"), ("fhir-validator", "3"), ("document-extractor", "4"))}

FAKE_KUBECTL = textwrap.dedent("""\
    #!{python}
    import json, os, sys
    with open(os.environ["FAKE_KUBECTL_LOG"], "a") as log:
        log.write(json.dumps(sys.argv[1:]) + "\\n")
    if sys.argv[1] == "get":
        print("1111111111111111111111111111111111111111", end="")
    """)


def arguments(**overrides):
    values = {"revision": REVISION, **{f"{name}-digest": value for name, value in DIGESTS.items()}, **overrides}
    return [item for name, value in values.items() for item in (f"--{name}", value)]


class SetRevisionTests(unittest.TestCase):
    def run_script(self, *extra):
        with tempfile.TemporaryDirectory() as directory:
            kubectl = Path(directory) / "kubectl"
            kubectl.write_text(FAKE_KUBECTL.format(python=sys.executable))
            kubectl.chmod(0o755)
            log = Path(directory) / "log"
            log.touch()
            environment = {**os.environ, "PATH": f"{directory}:{os.environ['PATH']}", "FAKE_KUBECTL_LOG": str(log)}
            result = subprocess.run([sys.executable, str(SCRIPT), *extra], capture_output=True, text=True,
                                    env=environment, timeout=30)
            return result, [json.loads(line) for line in log.read_text().splitlines()]

    def test_patches_only_the_revision_and_the_five_annotations_of_the_root(self):
        result, calls = self.run_script(*arguments())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"1111111111111111111111111111111111111111 -> {REVISION}", result.stdout)
        get, patch = calls
        self.assertEqual(get[:5], ["get", "application", "root-aws", "--namespace", "argocd"])
        self.assertEqual(patch[:7], ["patch", "application", "root-aws", "--namespace", "argocd", "--type", "merge"])
        self.assertIn("--field-manager=trove-deployment", patch)
        body = json.loads(patch[patch.index("--patch") + 1])
        annotations = body["spec"]["source"]["kustomize"].pop("commonAnnotations")
        self.assertEqual(body, {"spec": {"source": {"targetRevision": REVISION, "kustomize": {}}}})
        self.assertEqual(annotations, {"troveplatform.org/revision": REVISION,
                                       **{f"troveplatform.org/{name}-digest": value for name, value in DIGESTS.items()}})

        # The overlay reads exactly these annotations.
        overlay = yaml.safe_load((ROOT / "argocd-apps/aws/kustomization.yaml").read_text())
        self.assertEqual(set(overlay["commonAnnotations"]), set(annotations))

    def candidate(self, directory, **changes):
        images = {component: {"repository": f"ghcr.io/schmiedmayerlab/trove-{package}", "digest": DIGESTS[name],
                              "platforms": {"amd64": "sha256:" + "5" * 64, "arm64": "sha256:" + "6" * 64}}
                  for name, component, package in (("server", "server", "server"), ("web", "web", "web"),
                                                    ("fhir-validator", "validator", "fhir-validator"),
                                                    ("document-extractor", "authoring", "authoring-worker"))}
        evidence = {"schemaVersion": 1, "sourceRevision": REVISION, "run": "1", "attempt": "1",
                    "tag": f"sha-{REVISION}-1-1", "validatorIdentity": "sha256:" + "7" * 64, "images": images}
        for path, value in changes.items():
            component, field = path.split(".")
            evidence["images"][component][field] = value
        path = Path(directory) / "candidate.json"
        path.write_text(json.dumps(evidence))
        return str(path)

    def test_reads_the_revision_and_index_digests_from_the_publication_evidence(self):
        with tempfile.TemporaryDirectory() as directory:
            result, calls = self.run_script("--candidate", self.candidate(directory))
            self.assertEqual(result.returncode, 0, result.stderr)
            explicit, explicit_calls = self.run_script(*arguments())
            self.assertEqual(calls, explicit_calls)
            for change in ({"validator.repository": "ghcr.io/example/validator"}, {"web.digest": "sha256:abc"}):
                with self.subTest(change=change):
                    result, calls = self.run_script("--candidate", self.candidate(directory, **change))
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(calls, [])
            result, calls = self.run_script("--candidate", self.candidate(directory), "--revision", REVISION)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(calls, [])

    def test_uses_the_published_repositories_and_the_overlay_images(self):
        spec = importlib.util.spec_from_file_location("release_artifact", ROOT.parent / "scripts/release-artifact.py")
        release = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(release)
        script = importlib.util.spec_from_file_location("set_aws_revision", SCRIPT)
        command = importlib.util.module_from_spec(script)
        script.loader.exec_module(command)
        self.assertEqual(dict(command.CANDIDATE.values()), release.REPOSITORIES)
        overlay = yaml.safe_load((ROOT / "argocd-apps/aws/kustomization.yaml").read_text())
        patch = next(item["patch"] for item in overlay["patches"] if "kustomize" in item["patch"] and "images" in item["patch"])
        images = [image.split("@")[0] for image in yaml.safe_load(patch)[-1]["value"]["images"]]
        self.assertEqual(images, [command.CANDIDATE[name][1] for name in command.DIGESTS])

    def test_rejects_malformed_input_before_calling_kubectl(self):
        for name, value in (
            ("revision", REVISION[:-1]),
            ("revision", REVISION.upper()),
            ("revision", "main"),
            ("server-digest", "sha256:" + "a" * 63),
            ("web-digest", "sha1:" + "a" * 64),
            ("fhir-validator-digest", "sha256:" + "0" * 64),
            ("document-extractor-digest", "sha256:" + "A" * 64),
        ):
            with self.subTest(name=name, value=value):
                result, calls = self.run_script(*arguments(**{name: value}))
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(calls, [])
        result, calls = self.run_script("--revision", REVISION)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, [])


if __name__ == "__main__":
    unittest.main()
