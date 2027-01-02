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
IDENTITY = "sha256:" + "7" * 64

# Keeps the root Application in a JSON file. Standing in for the controller, a
# spec patch starts an operation with the patched source when "start_on_spec" is
# set, and a terminating status patch does so when "start_on_terminate" is set.
# Child Applications in "children" are listed by selector; the root gives them
# the revision in "child_revision" from the list call "children_updated_after" on,
# and a terminated child operation ends as Failed.
FAKE_KUBECTL = textwrap.dedent("""\
    #!{python}
    import copy, json, os, sys
    def merge(base, change):
        for key, value in change.items():
            base[key] = merge(base.get(key, {{}}), value) if isinstance(value, dict) else value
        return base
    def start(app):
        app["operation"] = {{"sync": {{"source": copy.deepcopy(app["spec"]["source"])}}}}
        app["status"]["operationState"] = {{"phase": "Running", "operation": copy.deepcopy(app["operation"])}}
    with open(os.environ["FAKE_KUBECTL_LOG"], "a") as log:
        log.write(json.dumps(sys.argv[1:]) + "\\n")
    path = os.environ["FAKE_KUBECTL_STATE"]
    state = json.load(open(path))
    if state.get("fail"):
        print(state["fail"], file=sys.stderr)
        sys.exit(1)
    children = state.setdefault("children", {{}})
    if sys.argv[1:3] == ["get", "applications"]:
        state["lists"] = state.get("lists", 0) + 1
        if state["lists"] > state.get("children_updated_after", 0):
            for child in children.values():
                for source in child["spec"].get("sources") or [child["spec"]["source"]]:
                    if source["repoURL"] == "https://github.com/SchmiedmayerLab/Trove.git":
                        source["targetRevision"] = state["child_revision"]
        print(json.dumps({{"items": list(children.values())}}))
        json.dump(state, open(path, "w"))
    elif sys.argv[1] == "get":
        print(json.dumps(state["app"]))
    elif sys.argv[3] in children:
        child = children[sys.argv[3]]
        body = json.loads(sys.argv[sys.argv.index("--patch") + 1])
        assert body["metadata"]["resourceVersion"] == child["metadata"]["resourceVersion"]
        child.pop("operation")
        child["status"]["operationState"]["phase"] = "Failed"
        json.dump(state, open(path, "w"))
    else:
        body = json.loads(sys.argv[sys.argv.index("--patch") + 1])
        merge(state["app"], body)
        if "spec" in body and state.get("start_on_spec"):
            start(state["app"])
        if body.get("status", {{}}).get("operationState", {{}}).get("phase") == "Terminating":
            state["app"].pop("operation")
            if state.get("start_on_terminate"):
                start(state["app"])
        json.dump(state, open(path, "w"))
    """)

ZERO = "sha256:" + "0" * 64


def source(revision, digest=ZERO, identity=ZERO):
    annotations = {"troveplatform.org/revision": revision}
    annotations.update({f"troveplatform.org/{name}-digest": digest for name in DIGESTS})
    annotations["troveplatform.org/fhir-validator-identity"] = identity
    return {"repoURL": "https://github.com/SchmiedmayerLab/Trove.git", "path": "TroveInfrastructure/argocd-apps/aws",
            "targetRevision": revision, "kustomize": {"patches": [{"patch": "site"}], "commonAnnotations": annotations}}


def application(revision="1" * 40, running=None):
    """The root at a revision with placeholder digests, optionally running an operation with the given source."""
    app = {"metadata": {"name": "root-aws", "resourceVersion": "7"}, "spec": {"source": source(revision)}, "status": {}}
    if running:
        app["operation"] = {"sync": {"source": running}}
        app["status"]["operationState"] = {"phase": "Running", "operation": {"sync": {"source": running}}}
    return app


def root_calls(calls):
    """The calls on root-aws, without the listing of its children."""
    return [call for call in calls if call[:2] != ["get", "applications"]]


def arguments(**overrides):
    values = {"revision": REVISION, **{f"{name}-digest": value for name, value in DIGESTS.items()},
              "fhir-validator-identity": IDENTITY, **overrides}
    return [item for name, value in values.items() for item in (f"--{name}", value)]


class SetRevisionTests(unittest.TestCase):
    def run_script(self, *extra, state=None):
        state = state or {"app": application(), "start_on_spec": True}
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / "state").write_text(json.dumps(state))
            kubectl = Path(directory) / "kubectl"
            kubectl.write_text(FAKE_KUBECTL.format(python=sys.executable))
            kubectl.chmod(0o755)
            log = Path(directory) / "log"
            log.touch()
            environment = {**os.environ, "PATH": f"{directory}:{os.environ['PATH']}", "FAKE_KUBECTL_LOG": str(log),
                           "FAKE_KUBECTL_STATE": str(Path(directory) / "state")}
            result = subprocess.run([sys.executable, str(SCRIPT), *extra], capture_output=True, text=True,
                                    env=environment, timeout=30)
            return result, [json.loads(line) for line in log.read_text().splitlines()]

    def test_patches_only_the_revision_and_the_six_annotations_of_the_root(self):
        result, calls = self.run_script(*arguments())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"1111111111111111111111111111111111111111 -> {REVISION}", result.stdout)
        self.assertIn(f"Argo CD started a sync of {REVISION}", result.stdout)
        get, patch = calls[:2]
        self.assertEqual(get[:5], ["get", "application", "root-aws", "--namespace", "argocd"])
        self.assertEqual([call[0] for call in root_calls(calls)[2:]], ["get", "get"])
        self.assertEqual(patch[:7], ["patch", "application", "root-aws", "--namespace", "argocd", "--type", "merge"])
        self.assertIn("--field-manager=trove-deployment", patch)
        body = json.loads(patch[patch.index("--patch") + 1])
        annotations = body["spec"]["source"]["kustomize"].pop("commonAnnotations")
        self.assertEqual(body, {"spec": {"source": {"targetRevision": REVISION, "kustomize": {}}}})
        self.assertEqual(annotations, {"troveplatform.org/revision": REVISION,
                                       **{f"troveplatform.org/{name}-digest": value for name, value in DIGESTS.items()},
                                       "troveplatform.org/fhir-validator-identity": IDENTITY})

        # The overlay reads exactly these annotations.
        overlay = yaml.safe_load((ROOT / "argocd-apps/aws/kustomization.yaml").read_text())
        self.assertEqual(set(overlay["commonAnnotations"]), set(annotations))

    def test_terminates_a_running_operation_of_the_previous_revision(self):
        stale = source("1" * 40)
        result, calls = self.run_script(*arguments(), "--wait-seconds", "0", state={
            "app": application(running=stale), "start_on_terminate": True})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Terminated the running operation", result.stdout)
        terminate = json.loads(calls[3][calls[3].index("--patch") + 1])
        self.assertEqual(terminate, {"metadata": {"resourceVersion": "7"},
                                     "status": {"operationState": {"phase": "Terminating"}}})

        # Without a sync of the patched source the command fails after the wait.
        result, _ = self.run_script(*arguments(), "--wait-seconds", "0", state={"app": application()})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"No sync of {REVISION} started", result.stderr)

    def test_terminates_an_operation_of_the_same_revision_with_other_digests(self):
        # The root already names the commit, and its running sync pinned the placeholder digests.
        running = source(REVISION)
        result, calls = self.run_script(*arguments(), "--wait-seconds", "0", state={
            "app": application(REVISION, running=running), "start_on_terminate": True})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Terminated the running operation", result.stdout)
        self.assertEqual([call[0] for call in root_calls(calls)], ["get", "patch", "get", "patch", "get"])

        # Not terminated, an operation with the old digests is no success.
        result, _ = self.run_script(*arguments(), "--wait-seconds", "0", state={
            "app": application(REVISION, running={**running, "kustomize": {}})})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Terminated the running operation", result.stdout)

        # A running sync of exactly the patched source is left alone.
        wanted = source(REVISION, DIGESTS["server"], IDENTITY)
        wanted["kustomize"]["commonAnnotations"].update(
            {f"troveplatform.org/{name}-digest": value for name, value in DIGESTS.items()})
        result, calls = self.run_script(*arguments(), "--wait-seconds", "0", state={
            "app": application(REVISION, running=wanted)})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[0] for call in root_calls(calls)], ["get", "patch", "get", "get"])

    def wanted(self):
        source_ = source(REVISION, identity=IDENTITY)
        source_["kustomize"]["commonAnnotations"].update(
            {f"troveplatform.org/{name}-digest": value for name, value in DIGESTS.items()})
        return source_

    def test_starts_a_new_sync_after_a_failed_one_of_the_same_source(self):
        # A sync of the candidate ran into the timeout or its retry limit; Argo CD does not retry it.
        app = application(REVISION)
        app["spec"]["source"] = self.wanted()
        app["spec"]["syncPolicy"] = {"retry": {"limit": 5}, "syncOptions": ["ServerSideApply=true"]}
        app["status"]["operationState"] = {"phase": "Failed", "operation": {"sync": {"source": self.wanted()}}}
        result, calls = self.run_script(*arguments(), "--wait-seconds", "0", state={"app": app})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Started a new sync", result.stdout)
        self.assertEqual([call[0] for call in root_calls(calls)], ["get", "patch", "get", "get", "patch", "get"])
        start = json.loads(calls[4][calls[4].index("--patch") + 1])
        self.assertEqual(start, {"metadata": {"resourceVersion": "7"}, "operation": {
            "sync": {"source": self.wanted(), "prune": True, "syncOptions": ["ServerSideApply=true"]},
            "initiatedBy": {"username": "trove-deployment"}, "retry": {"limit": 5}}})

        # A succeeded operation of the same source needs nothing.
        app["status"]["operationState"]["phase"] = "Succeeded"
        result, calls = self.run_script(*arguments(), "--wait-seconds", "0", state={"app": app})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[0] for call in root_calls(calls)], ["get", "patch", "get", "get"])

    def test_refuses_while_a_restore_holds_sync(self):
        app = application()
        app["spec"]["syncPolicy"] = {"automated": {"prune": True, "selfHeal": True, "enabled": False}}
        result, calls = self.run_script(*arguments(), "--wait-seconds", "0", state={"app": app})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("held off by a restore", result.stderr)
        self.assertFalse([call for call in calls if call[0] == "patch"])
        # A failed sync of the same source is not restarted while held either.
        app = application(REVISION)
        app["spec"]["source"] = self.wanted()
        app["spec"]["syncPolicy"] = {"automated": {"enabled": False}}
        app["status"]["operationState"] = {"phase": "Failed", "operation": {"sync": {"source": self.wanted()}}}
        root = type("Root", (), {"get": lambda self: app, "patch": lambda self, body: self.patches.append(body),
                                 "patches": []})()
        sys.path.insert(0, str(SCRIPT.parent))
        import set_aws_revision as revision

        with self.assertRaises(revision.Held):
            revision.wait_for_operation(root, REVISION, 0)
        self.assertEqual(root.patches, [])

    def test_keeps_an_operation_whose_source_matches_or_is_unknown(self):
        # Argo CD's copy drops empty values that the stored spec may hold.
        app = application(REVISION)
        app["spec"]["source"] = {**self.wanted(), "namespace": ""}
        app["spec"]["source"]["kustomize"] = {**self.wanted()["kustomize"], "forceCommonAnnotations": False, "images": []}
        app["operation"] = {"sync": {"source": self.wanted()}}
        app["status"]["operationState"] = {"phase": "Running", "operation": app["operation"]}
        result, calls = self.run_script(*arguments(), "--wait-seconds", "0", state={"app": app})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[0] for call in root_calls(calls)], ["get", "patch", "get", "get"])

        # A manual sync names no source in the operation; its sync result shows it uses the spec.
        app = application(REVISION)
        app["spec"]["source"] = self.wanted()
        app["operation"] = {"sync": {"revision": REVISION}}
        app["status"]["operationState"] = {"phase": "Running", "operation": app["operation"],
                                           "syncResult": {"source": self.wanted()}}
        result, calls = self.run_script(*arguments(), "--wait-seconds", "0", state={"app": app})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[0] for call in root_calls(calls)], ["get", "patch", "get", "get"])

        # A manual sync of another commit is stale although its sync result names the spec's source.
        app["operation"] = {"sync": {"revision": "1" * 40}}
        app["status"]["operationState"]["operation"] = app["operation"]
        result, calls = self.run_script(*arguments(), "--wait-seconds", "0", state={"app": app, "start_on_terminate": True})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Terminated the running operation", result.stdout)
        app["operation"] = {"sync": {"revision": REVISION}}
        app["status"]["operationState"]["operation"] = app["operation"]

        # Without any recorded source the operation is not terminated.
        app["status"]["operationState"].pop("syncResult")
        result, calls = self.run_script(*arguments(), "--wait-seconds", "0", state={"app": app})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual([call[0] for call in root_calls(calls)], ["get", "patch", "get", "get"])

    def child(self, name, pinned, multiple=False, operation=True):
        repository = {"repoURL": "https://github.com/SchmiedmayerLab/Trove.git", "path": f"TroveInfrastructure/{name}",
                      "targetRevision": "1" * 40}
        chart = {"repoURL": "https://traefik.github.io/charts", "chart": "traefik", "targetRevision": "42.4.0"}
        spec = {"sources": [chart, repository]} if multiple else {"source": repository}
        app = {"metadata": {"name": name, "resourceVersion": "3"}, "spec": spec, "status": {}}
        if operation:
            sync = {}
            if pinned:
                pinned_sources = [{**chart}, {**repository, "targetRevision": pinned}]
                sync = {"sources": pinned_sources} if multiple else {"source": pinned_sources[1]}
            app["operation"] = {"sync": sync}
            app["status"]["operationState"] = {"phase": "Running", "operation": app["operation"]}
        return app

    def run_with_children(self, children, wait="0", **state):
        return self.run_script(*arguments(), "--wait-seconds", wait, state={
            "app": application(), "start_on_spec": True, "child_revision": REVISION,
            "children": {child["metadata"]["name"]: child for child in children}, **state})

    def test_ends_stale_child_operations_once_the_root_gives_the_children_the_new_revision(self):
        children = [self.child("infrastructure", "1" * 40), self.child("traefik", "1" * 40, multiple=True),
                    self.child("apps", REVISION), self.child("unknown", None), self.child("idle", None, operation=False)]
        result, calls = self.run_with_children(children)
        self.assertEqual(result.returncode, 0, result.stderr)
        ended = [call[2] for call in calls if call[0] == "patch" and call[2] != "root-aws"]
        self.assertEqual(sorted(ended), ["infrastructure", "traefik"])
        self.assertIn(f"infrastructure: ended the running operation of {'1' * 40}; Argo CD syncs {REVISION}", result.stdout)
        self.assertIn(f"apps: left alone: the running operation uses {REVISION}", result.stdout)
        self.assertIn("unknown: left alone: the running operation names no source", result.stdout)
        self.assertIn("idle: no running operation", result.stdout)
        selector = next(call for call in calls if call[:2] == ["get", "applications"])
        self.assertEqual(selector[selector.index("--selector") + 1],
                         "troveplatform.org/revision-source in (single,multiple)")

    def test_judges_a_child_only_after_the_root_has_updated_it_and_within_the_wait(self):
        # The root has not yet given the child the new revision: its operation is not ended.
        result, calls = self.run_with_children([self.child("infrastructure", "1" * 40)], children_updated_after=99)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"infrastructure: the root has not yet given it {REVISION}", result.stdout)
        self.assertFalse([call for call in calls if call[0] == "patch" and call[2] == "infrastructure"])

        # Once the root updates it, the stale operation is ended.
        result, calls = self.run_with_children([self.child("infrastructure", "1" * 40)], wait="30",
                                               children_updated_after=1)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len([call for call in calls if call[:2] == ["get", "applications"]]), 2)
        self.assertTrue([call for call in calls if call[0] == "patch" and call[2] == "infrastructure"])

    def test_names_the_placeholder_digest(self):
        result, calls = self.run_script(*arguments(**{"web-digest": ZERO}))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("placeholder digest", result.stderr)
        self.assertEqual(calls, [])

    def test_reports_the_error_of_a_failed_kubectl_call(self):
        result, _ = self.run_script(*arguments(), state={"fail": "Error from server (Forbidden): denied"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Error from server (Forbidden): denied", result.stderr)

    def candidate(self, directory, **changes):
        images = {component: {"repository": f"ghcr.io/schmiedmayerlab/trove-{package}", "digest": DIGESTS[name],
                              "platforms": {"amd64": "sha256:" + "5" * 64, "arm64": "sha256:" + "6" * 64}}
                  for name, component, package in (("server", "server", "server"), ("web", "web", "web"),
                                                    ("fhir-validator", "validator", "fhir-validator"),
                                                    ("document-extractor", "authoring", "authoring-worker"))}
        evidence = {"schemaVersion": 1, "sourceRevision": REVISION, "run": "1", "attempt": "1",
                    "tag": f"sha-{REVISION}-1-1", "validatorIdentity": IDENTITY, "images": images}
        for path, value in changes.items():
            if path == "validatorIdentity":
                evidence[path] = value
                continue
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
            for change in ({"validator.repository": "ghcr.io/example/validator"}, {"web.digest": "sha256:abc"},
                           {"validatorIdentity": ZERO}, {"validatorIdentity": None}):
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

        def repositories(target):
            images, = (operation["value"]["images"] for item in overlay["patches"]
                       if item.get("target") == {"kind": "Application", "name": target}
                       for operation in yaml.safe_load(item["patch"])
                       if operation["path"] == "/spec/source/kustomize")
            return [image.split("@")[0] for image in images]

        self.assertEqual(repositories("apps"), [command.CANDIDATE[name][1] for name in command.DIGESTS])
        self.assertEqual(repositories("infrastructure"), [command.CANDIDATE["server"][1]])

    def test_rejects_malformed_input_before_calling_kubectl(self):
        for name, value in (
            ("revision", REVISION[:-1]),
            ("revision", REVISION.upper()),
            ("revision", "main"),
            ("server-digest", "sha256:" + "a" * 63),
            ("web-digest", "sha1:" + "a" * 64),
            ("fhir-validator-digest", "sha256:" + "0" * 64),
            ("document-extractor-digest", "sha256:" + "A" * 64),
            ("fhir-validator-identity", ZERO),
            ("fhir-validator-identity", "7" * 64),
        ):
            with self.subTest(name=name, value=value):
                result, calls = self.run_script(*arguments(**{name: value}))
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(calls, [])
        result, calls = self.run_script("--revision", REVISION)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, [])
        without_identity = arguments()[:-2]
        self.assertEqual(arguments()[-2], "--fhir-validator-identity")
        result, calls = self.run_script(*without_identity)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, [])


if __name__ == "__main__":
    unittest.main()
