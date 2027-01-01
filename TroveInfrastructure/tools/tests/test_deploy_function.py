# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Run the deployment function against a stand-in registry and Kubernetes API."""

import contextlib
import copy
import hashlib
import io
import json
from pathlib import Path
import sys
import types
import unittest
import urllib.error
import urllib.parse
import urllib.request

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import deploy_function  # noqa: E402
import set_aws_revision  # noqa: E402

REVISION = "0123456789abcdef0123456789abcdef01234567"
OTHER = "fedcba9876543210fedcba9876543210fedcba98"
IDENTITY = "sha256:" + "7" * 64
ENDPOINT = "https://EXAMPLE.gr7.eu-central-1.eks.amazonaws.com"
ROOT_URL = ENDPOINT + "/apis/argoproj.io/v1alpha1/namespaces/argocd/applications/root-aws"
REPOSITORIES = {component: repository for component, repository in set_aws_revision.CANDIDATE.values()}


def digest_of(content: bytes) -> str:
    return "sha256:" + hashlib.sha256(content).hexdigest()


class Response(contextlib.AbstractContextManager):
    def __init__(self, content: bytes):
        self.content = content

    def read(self, limit=-1):
        return self.content if limit < 0 else self.content[:limit]

    def __exit__(self, *_):
        return False


def http_error(url, code, body=b"{}"):
    return urllib.error.HTTPError(url, code, "error", {}, io.BytesIO(body))


class FakeRegistry:
    """Image indexes of the four repositories, built from the given label revision."""

    def __init__(self, revision=REVISION, platforms=("amd64", "arm64")):
        self.blobs = {}
        self.digests = {}
        for component, repository in REPOSITORIES.items():
            entries = []
            for architecture in platforms:
                config = self.add(repository, {"architecture": architecture, "os": "linux", "repository": repository,
                                               "config": {"Labels": {deploy_function.REVISION_LABEL: revision}}})
                manifest = self.add(repository, {"schemaVersion": 2, "config": {"digest": config, "size": 1},
                                                 "layers": []})
                attestation = self.add(repository, {"schemaVersion": 2, "layers": []})
                entries += [{"digest": manifest, "size": 1, "platform": {"os": "linux", "architecture": architecture}},
                            {"digest": attestation, "size": 1, "platform": {"os": "unknown", "architecture": "unknown"},
                             "annotations": {"vnd.docker.reference.type": "attestation-manifest",
                                             "vnd.docker.reference.digest": manifest}}]
            self.digests[component] = self.add(repository, {"schemaVersion": 2, "manifests": entries})

    def add(self, repository, document):
        content = json.dumps(document).encode()
        self.blobs[(repository.removeprefix("ghcr.io/"), digest_of(content))] = content
        return digest_of(content)

    def answer(self, request):
        url = urllib.parse.urlsplit(request.full_url)
        if url.path == "/token":
            scope = urllib.parse.parse_qs(url.query)["scope"][0]
            return json.dumps({"token": "anonymous-" + scope}).encode()
        path, kind, reference = url.path.removeprefix("/v2/").rsplit("/", 2)
        assert kind in ("manifests", "blobs")
        assert request.unredirected_hdrs.get("Authorization") == f"Bearer anonymous-repository:{path}:pull"
        if (path, reference) not in self.blobs:
            raise http_error(request.full_url, 404)
        return self.blobs[(path, reference)]


class FakeKubernetes:
    """The root Application. A spec patch starts an operation with the patched source, like the controller."""

    def __init__(self, running=None, revision="1" * 40):
        annotations = {name: "sha256:" + "0" * 64 for name in set_aws_revision.patch(revision, {
            name: "sha256:" + "0" * 64 for name in set_aws_revision.DIGESTS}, IDENTITY)["spec"]["source"]["kustomize"]["commonAnnotations"]}
        annotations["troveplatform.org/revision"] = revision
        self.app = {"metadata": {"name": "root-aws", "resourceVersion": "7"}, "status": {}, "spec": {"source": {
            "repoURL": "https://github.com/SchmiedmayerLab/Trove.git", "path": "TroveInfrastructure/argocd-apps/aws",
            "targetRevision": revision,
            "kustomize": {"patches": [{"patch": "site"}], "commonAnnotations": annotations}}}}
        if running:
            self.app["operation"] = {"sync": {"source": running}}
            self.app["status"]["operationState"] = {"phase": "Running", "operation": {"sync": {"source": running}}}

    def answer(self, request):
        assert request.unredirected_hdrs.get("Authorization") == "Bearer token"
        if request.get_method() == "GET":
            assert request.full_url == ROOT_URL
            return json.dumps(self.app).encode()
        assert request.get_method() == "PATCH"
        assert request.full_url == ROOT_URL + "?fieldManager=trove-deployment"
        assert request.headers["Content-type"] == "application/merge-patch+json"
        body = json.loads(request.data)
        if "metadata" in body and body["metadata"]["resourceVersion"] != self.app["metadata"]["resourceVersion"]:
            raise http_error(request.full_url, 409, b'{"message": "the object has been modified"}')
        merge(self.app, body)
        self.app["metadata"]["resourceVersion"] = str(int(self.app["metadata"]["resourceVersion"]) + 1)
        if "operation" in body:
            self.app["status"]["operationState"] = {"phase": "Running", "operation": body["operation"]}
        elif "spec" in body and "operation" not in self.app and not getattr(self, "restart_on_operation", False):
            self.app["operation"] = {"sync": {"source": copy.deepcopy(self.app["spec"]["source"])}}
        if body.get("status", {}).get("operationState", {}).get("phase") == "Terminating":
            self.app.pop("operation")
            self.app["operation"] = {"sync": {"source": copy.deepcopy(self.app["spec"]["source"])}}
        return json.dumps(self.app).encode()


def merge(base, change):
    for key, value in change.items():
        base[key] = merge(base.get(key, {}), value) if isinstance(value, dict) else value
    return base


class FakeOpener:
    """Routes requests to the registry or the Kubernetes API and records them."""

    def __init__(self, registry, kubernetes):
        self.registry, self.kubernetes, self.requests = registry, kubernetes, []

    def open(self, request, timeout):
        self.requests.append(request)
        host = urllib.parse.urlsplit(request.full_url).hostname
        service = self.registry if host == "ghcr.io" else self.kubernetes
        return Response(service.answer(request))

    def kubernetes_requests(self):
        return [request for request in self.requests if "ghcr.io" not in request.full_url]


def event(registry, revision=REVISION):
    return {"revision": revision, "images": {component: {"repository": repository, "digest": registry.digests[component]}
                                             for component, repository in REPOSITORIES.items()},
            "validatorIdentity": IDENTITY}


def leaves(value, prefix=()):
    if isinstance(value, dict):
        return {leaf for key, item in value.items() for leaf in leaves(item, prefix + (key,))}
    return {prefix}


class DeployFunctionTests(unittest.TestCase):
    def run_function(self, request, registry=None, kubernetes=None):
        registry = registry or FakeRegistry()
        kubernetes = kubernetes or FakeKubernetes()
        opener = FakeOpener(registry, kubernetes)
        result = deploy_function.deploy(request, deploy_function.Registry(opener), lambda deployment: deploy_function.Kubernetes(
            ENDPOINT, opener, lambda: "token", deployment))
        return result, opener

    def test_deploys_a_published_candidate_and_writes_only_the_revision_and_annotations(self):
        registry = FakeRegistry()
        result, opener = self.run_function(event(registry), registry)
        self.assertEqual(result, {"previousRevision": "1" * 40, "revision": REVISION})
        requests = opener.kubernetes_requests()
        self.assertEqual([request.get_method() for request in requests], ["GET", "PATCH", "GET", "GET"])
        body = json.loads(requests[1].data)
        allowed = {("spec", "source", "targetRevision")} | {
            ("spec", "source", "kustomize", "commonAnnotations", f"troveplatform.org/{name}")
            for name in ["revision", "fhir-validator-identity", *(f"{digest}-digest" for digest in set_aws_revision.DIGESTS)]}
        self.assertEqual(leaves(body), allowed)
        self.assertEqual(body["spec"]["source"]["kustomize"]["commonAnnotations"]["troveplatform.org/fhir-validator-identity"],
                         IDENTITY)
        self.assertEqual(body["spec"]["source"]["kustomize"]["commonAnnotations"]["troveplatform.org/server-digest"],
                         registry.digests["server"])

        # Every image index, platform manifest and configuration was read; the attestations were not.
        read = {urllib.parse.urlsplit(request.full_url).path for request in opener.requests if "/v2/" in request.full_url}
        self.assertEqual(len(read), 4 * 5)
        token_requests = [request for request in opener.requests if request.full_url.startswith("https://ghcr.io/token")]
        self.assertEqual(len(token_requests), 4)
        self.assertTrue(all("Authorization" not in request.unredirected_hdrs for request in token_requests))
        # The bearer token is never forwarded along a redirect.
        self.assertTrue(all("Authorization" not in request.headers for request in opener.requests))

    def test_ends_a_running_operation_of_another_source(self):
        registry = FakeRegistry()
        stale = FakeKubernetes().app["spec"]["source"]
        result, opener = self.run_function(event(registry), registry, FakeKubernetes(running=stale))
        self.assertEqual(result["revision"], REVISION)
        patches = [json.loads(request.data) for request in opener.kubernetes_requests() if request.get_method() == "PATCH"]
        self.assertEqual(patches[1], {"metadata": {"resourceVersion": "8"},
                                      "status": {"operationState": {"phase": "Terminating"}}})
        self.assertEqual(len(patches), 2)

    def test_the_client_refuses_any_other_patch(self):
        registry = FakeRegistry()
        opener = FakeOpener(registry, FakeKubernetes())
        deployment = set_aws_revision.patch(REVISION, {name: "sha256:" + "1" * 64 for name in set_aws_revision.DIGESTS}, IDENTITY)
        client = deploy_function.Kubernetes(ENDPOINT, opener, lambda: "token", deployment)
        for body in (
            {"spec": {"syncPolicy": None}},
            {"spec": {"source": {"targetRevision": REVISION, "path": "elsewhere"}}},
            set_aws_revision.patch(OTHER, {name: "sha256:" + "1" * 64 for name in set_aws_revision.DIGESTS}, IDENTITY),
            set_aws_revision.patch(REVISION, {name: "sha256:" + "1" * 64 for name in set_aws_revision.DIGESTS},
                                   "sha256:" + "8" * 64),
            merge(copy.deepcopy(deployment), {"spec": {"source": {"kustomize": {"patches": []}}}}),
            merge(copy.deepcopy(deployment), {"metadata": {"labels": {"a": "b"}}}),
            {"metadata": {"resourceVersion": "7"}, "status": {"operationState": {"phase": "Succeeded"}}},
            {"metadata": {"resourceVersion": "7", "name": "x"}, "status": {"operationState": {"phase": "Terminating"}}},
            {"metadata": {"resourceVersion": 7}, "status": {"operationState": {"phase": "Terminating"}}},
            {"operation": None},
            restart_body(deployment, revision=OTHER),
            restart_body(deployment, digest="sha256:" + "2" * 64),
            restart_body(deployment, extra={"syncStrategy": {"apply": {"force": True}}}),
            restart_body(deployment, username="admin"),
            restart_body(deployment, prune=False),
            merge(restart_body(deployment), {"operation": {"sync": {"source": {"repoURL": "https://example.org/x.git"}}}}),
            merge(restart_body(deployment), {"operation": {"sync": {"source": {"path": "TroveInfrastructure/argocd-apps/dev"}}}}),
            {**restart_body(deployment), "spec": {"source": {"targetRevision": REVISION}}},
        ):
            with self.subTest(body=body):
                with self.assertRaises(deploy_function.Refused):
                    client.patch(body)
        self.assertEqual(opener.requests, [])
        client.patch(deployment)
        client.patch(set_aws_revision.terminate("8"))
        client.patch(restart_body(deployment, version="9"))
        self.assertEqual(len(opener.requests), 3)

    def test_restarts_a_failed_sync_of_the_same_source(self):
        registry = FakeRegistry()
        request = event(registry)
        kubernetes = FakeKubernetes()
        digests = {name: registry.digests[component] for name, (component, _) in set_aws_revision.CANDIDATE.items()}
        kubernetes.app["spec"]["source"] = merge(kubernetes.app["spec"]["source"], copy.deepcopy(
            set_aws_revision.patch(REVISION, digests, IDENTITY)["spec"]["source"]))
        kubernetes.app["spec"]["syncPolicy"] = {"retry": {"limit": 5}, "syncOptions": ["ServerSideApply=true"]}
        kubernetes.app["status"]["operationState"] = {
            "phase": "Failed", "operation": {"sync": {"source": copy.deepcopy(kubernetes.app["spec"]["source"])}}}
        kubernetes.restart_on_operation = True
        result, opener = self.run_function(request, registry, kubernetes)
        self.assertEqual(result["revision"], REVISION)
        patches = [json.loads(request.data) for request in opener.kubernetes_requests() if request.get_method() == "PATCH"]
        self.assertEqual(len(patches), 2)
        self.assertEqual(set(patches[1]), {"metadata", "operation"})
        self.assertEqual(patches[1]["operation"]["sync"]["source"]["targetRevision"], REVISION)

    def test_confirms_the_deployed_digests_without_writing(self):
        registry = FakeRegistry()
        digests = {name: registry.digests[component] for name, (component, _) in set_aws_revision.CANDIDATE.items()}
        def deployed(**changes):
            kubernetes = FakeKubernetes()
            merge(kubernetes.app["spec"]["source"], copy.deepcopy(set_aws_revision.patch(REVISION, digests, IDENTITY)["spec"]["source"]))
            source = kubernetes.app["spec"]["source"]
            kubernetes.app["status"] = {"sync": {"status": "Synced", "revision": REVISION, "comparedTo": {"source": copy.deepcopy(source)}}, "health": {"status": "Healthy"}, "operationState": {
                "phase": "Succeeded", "operation": {"sync": {"source": copy.deepcopy(kubernetes.app["spec"]["source"])}}}}
            merge(kubernetes.app, changes)
            return kubernetes
        request = {**event(registry), "confirmOnly": True}
        result, opener = self.run_function(request, registry, deployed())
        self.assertEqual(result, {"previousRevision": REVISION, "revision": REVISION})
        self.assertEqual([item.get_method() for item in opener.kubernetes_requests()], ["GET"])

        annotations = lambda **values: {"spec": {"source": {"kustomize": {"commonAnnotations": {
            f"troveplatform.org/{name.replace('_', '-')}": value for name, value in values.items()}}}}}
        for changes, message in (
            (annotations(web_digest="sha256:" + "4" * 64), "with other image digests.*operator command"),
            (annotations(fhir_validator_identity="sha256:" + "4" * 64), "with other image digests"),
            ({"spec": {"source": {"targetRevision": OTHER}}}, "with other image digests"),
            ({"status": {"operationState": {"phase": "Running"}}}, "has not completed the sync"),
            ({"status": {"operationState": {"phase": "Failed"}}}, "has not completed the sync"),
            ({"status": {"operationState": {"operation": {"sync": {"source": {"targetRevision": OTHER}}}}}}, "has not completed the sync"),
            ({"status": {"sync": {"status": "OutOfSync"}}}, "has not completed the sync"),
            # The revision that Argo CD synchronized, missing or another one.
            ({"status": {"sync": {"revision": None}}}, "has not completed the sync"),
            ({"status": {"sync": {"revision": OTHER}}}, "has not completed the sync"),
            ({"status": {"sync": {"comparedTo": {"source": {"targetRevision": OTHER}}}}}, "has not completed the sync"),
            ({"status": {"health": {"status": "Progressing"}}}, "has not completed the sync"),
            ({"status": {"health": None}}, "has not completed the sync"),
            ({"operation": {"sync": {}}}, "has not completed the sync"),
        ):
            kubernetes = deployed(**changes)
            before = copy.deepcopy(kubernetes.app)
            with self.subTest(changes=changes), self.assertRaisesRegex(deploy_function.Refused, message) as refusal:
                self.run_function(request, registry, kubernetes)
            # Only an unfinished sync is worth another question.
            self.assertEqual(isinstance(refusal.exception, deploy_function.Unfinished), "has not completed" in message)
            self.assertEqual(kubernetes.app, before)
        # A status without the synchronized revision.
        kubernetes = deployed()
        del kubernetes.app["status"]["sync"]["revision"]
        before = copy.deepcopy(kubernetes.app)
        with self.assertRaisesRegex(deploy_function.Unfinished, "has not completed the sync"):
            self.run_function(request, registry, kubernetes)
        self.assertEqual(kubernetes.app, before)
        with self.assertRaises(set_aws_revision.Held):
            self.run_function(request, registry, deployed(spec={"syncPolicy": {"automated": {"enabled": False}}}))
        for value in (False, None, "true", 1):
            with self.subTest(value=value), self.assertRaisesRegex(deploy_function.Refused, "confirmOnly only as true"):
                self.run_function({**request, "confirmOnly": value}, registry, deployed())

    def test_a_release_over_the_unfinished_rollout_of_another_candidate_of_its_commit(self):
        first, second = FakeRegistry(), FakeRegistry(platforms=("amd64",))
        kubernetes = FakeKubernetes()
        self.run_function(event(first), first, kubernetes)
        # The deployment job of the first candidate has timed out, and its sync still runs.
        kubernetes.app["status"]["operationState"] = {"phase": "Running", "operation": copy.deepcopy(kubernetes.app["operation"])}
        self.run_function(event(second), second, kubernetes)
        status = kubernetes.app["status"]
        def confirm(registry):
            return self.run_function({**event(registry), "confirmOnly": True}, registry, kubernetes)
        # A pod of the first candidate can already serve the commit.
        with self.assertRaises(deploy_function.Unfinished):
            confirm(second)
        operation = kubernetes.app.pop("operation")
        source = copy.deepcopy(kubernetes.app["spec"]["source"])
        status.update({"operationState": {"phase": "Failed", "operation": operation}, "health": {"status": "Degraded"},
                       "sync": {"status": "Synced", "revision": REVISION, "comparedTo": {"source": source}}})
        with self.assertRaises(deploy_function.Unfinished):
            confirm(second)
        status["operationState"]["phase"], status["health"]["status"] = "Succeeded", "Healthy"
        self.assertEqual(confirm(second)[0]["revision"], REVISION)
        with self.assertRaisesRegex(deploy_function.Refused, "with other image digests"):
            confirm(first)

    def test_rejects_malformed_requests_before_any_call(self):
        registry = FakeRegistry()
        valid = event(registry)

        def changed(change):
            request = copy.deepcopy(valid)
            change(request)
            return request

        for name, request in {
            "not an object": [valid],
            "extra field": {**valid, "sourceRevision": REVISION},
            "missing images": {"revision": REVISION, "validatorIdentity": IDENTITY},
            "missing validator identity": {key: value for key, value in valid.items() if key != "validatorIdentity"},
            "placeholder validator identity": {**valid, "validatorIdentity": "sha256:" + "0" * 64},
            "unprefixed validator identity": {**valid, "validatorIdentity": "7" * 64},
            "numeric validator identity": {**valid, "validatorIdentity": 7},
            "short revision": {**valid, "revision": REVISION[:-1]},
            "uppercase revision": {**valid, "revision": REVISION.upper()},
            "branch revision": {**valid, "revision": "main"},
            "numeric revision": {**valid, "revision": 1},
            "missing image": changed(lambda request: request["images"].pop("web")),
            "extra image": changed(lambda request: request["images"].update(extra=request["images"]["web"])),
            "extra image field": changed(lambda request: request["images"]["web"].update(platforms={})),
            "other repository": changed(lambda request: request["images"]["validator"].update(
                repository="ghcr.io/example/trove-fhir-validator")),
            "tagged image": changed(lambda request: request["images"]["server"].update(digest="latest")),
            "short digest": changed(lambda request: request["images"]["server"].update(digest="sha256:" + "a" * 63)),
            "uppercase digest": changed(lambda request: request["images"]["server"].update(digest="sha256:" + "A" * 64)),
            "placeholder digest": changed(lambda request: request["images"]["authoring"].update(digest="sha256:" + "0" * 64)),
            "numeric digest": changed(lambda request: request["images"]["authoring"].update(digest=0)),
        }.items():
            with self.subTest(name):
                opener = FakeOpener(registry, FakeKubernetes())
                with self.assertRaises(deploy_function.Refused):
                    deploy_function.deploy(request, deploy_function.Registry(opener), lambda deployment: self.fail())
                self.assertEqual(opener.requests, [])

    def test_rejects_unpublished_or_mislabeled_images_before_patching(self):
        published = FakeRegistry()
        cases = {
            "unpublished digest": (published, changed_digest(event(published), "web", "sha256:" + "9" * 64)),
            "label of another commit": (FakeRegistry(revision=OTHER), None),
            "no image for the nodes": (FakeRegistry(platforms=("arm64",)), None),
            "content of another digest": (tampered(FakeRegistry()), None),
        }
        for name, (registry, request) in cases.items():
            with self.subTest(name):
                kubernetes = FakeKubernetes()
                opener = FakeOpener(registry, kubernetes)
                with self.assertRaises(deploy_function.Refused):
                    deploy_function.deploy(request or event(registry), deploy_function.Registry(opener),
                                           lambda deployment: self.fail("patched an unverified candidate"))
                self.assertEqual(opener.kubernetes_requests(), [])

    def test_refuses_an_index_entry_without_a_platform(self):
        registry = FakeRegistry()
        repository = REPOSITORIES["web"]
        key = (repository.removeprefix("ghcr.io/"), registry.digests["web"])
        index = json.loads(registry.blobs.pop(key))
        index["manifests"].append({"digest": index["manifests"][0]["digest"], "size": 1})
        registry.digests["web"] = registry.add(repository, index)
        opener = FakeOpener(registry, FakeKubernetes())
        with self.assertRaisesRegex(deploy_function.Refused, "without a platform"):
            deploy_function.deploy(event(registry), deploy_function.Registry(opener), lambda deployment: self.fail())
        self.assertEqual(opener.kubernetes_requests(), [])

    def test_follows_redirects_only_to_https(self):
        handler = deploy_function.HTTPSRedirects()
        request = urllib.request.Request("https://ghcr.io/v2/schmiedmayerlab/trove-web/blobs/sha256:" + "1" * 64)
        with self.assertRaises(deploy_function.Refused):
            handler.redirect_request(request, None, 307, "redirect", {}, "http://example.org/blob")
        followed = handler.redirect_request(request, None, 307, "redirect", {}, "https://pkg-containers.githubusercontent.com/blob")
        self.assertEqual(followed.full_url, "https://pkg-containers.githubusercontent.com/blob")

    def test_the_shared_deploy_never_reaches_the_operator_child_handling(self):
        # deploy() and everything it calls use only the client's get and patch of root-aws; the child
        # handling lists and patches other Applications through kubectl and runs only in the operator command.
        import inspect
        for function in (set_aws_revision.deploy, set_aws_revision.wait_for_operation,
                         set_aws_revision.terminate_stale_operation):
            source = inspect.getsource(function)
            self.assertNotIn("kubectl(", source)
            self.assertNotIn("end_stale_children", source)
        self.assertNotIn("end_stale_children", inspect.getsource(deploy_function))
        self.assertIn("end_stale_children", inspect.getsource(set_aws_revision.main))

    def test_restart_source_constants_name_the_committed_root(self):
        import yaml
        root = yaml.safe_load((Path(__file__).resolve().parents[2] / "argocd-apps/aws/root-app.yaml").read_text())
        self.assertEqual((root["spec"]["source"]["repoURL"], root["spec"]["source"]["path"]),
                         (deploy_function.ROOT_REPOSITORY, deploy_function.ROOT_PATH))

    def test_token_is_a_presigned_caller_identity_request_for_the_cluster(self):
        calls = {}

        class Client:
            meta = types.SimpleNamespace(events=types.SimpleNamespace(
                register=lambda name, handler: calls.update(event=name, handler=handler)))

            def generate_presigned_url(self, operation, Params, ExpiresIn, HttpMethod):
                request = types.SimpleNamespace(headers={})
                calls["handler"](request=request)
                calls.update(operation=operation, expires=ExpiresIn, method=HttpMethod, headers=request.headers)
                return "https://sts.eu-central-1.amazonaws.com/?Action=GetCallerIdentity&X-Amz-Signature=abc"

        class Session:
            def client(self, service, region_name, endpoint_url):
                calls.update(service=service, region=region_name, endpoint=endpoint_url)
                return Client()

        boto3 = types.ModuleType("boto3")
        boto3.session = types.SimpleNamespace(Session=Session)
        sys.modules["boto3"] = boto3
        try:
            token = deploy_function.cluster_token("trove-test", "eu-central-1")
        finally:
            del sys.modules["boto3"]
        self.assertEqual(calls["event"], "before-sign.sts.GetCallerIdentity")
        self.assertEqual(calls["headers"], {"x-k8s-aws-id": "trove-test"})
        self.assertEqual((calls["operation"], calls["method"], calls["expires"]), ("get_caller_identity", "GET", 60))
        self.assertEqual(calls["endpoint"], "https://sts.eu-central-1.amazonaws.com")
        self.assertTrue(token.startswith("k8s-aws-v1."))
        self.assertNotIn("=", token)


def restart_body(deployment, revision=None, digest=None, extra=None, username="trove-deployment", prune=True,
                 version="8"):
    source = copy.deepcopy(deployment["spec"]["source"])
    source["repoURL"] = "https://github.com/SchmiedmayerLab/Trove.git"
    source["path"] = "TroveInfrastructure/argocd-apps/aws"
    if revision:
        source["targetRevision"] = revision
    if digest:
        source["kustomize"]["commonAnnotations"]["troveplatform.org/web-digest"] = digest
    sync = {"source": source, "prune": prune, "syncOptions": ["ServerSideApply=true"], **(extra or {})}
    return {"metadata": {"resourceVersion": version},
            "operation": {"sync": sync, "initiatedBy": {"username": username}, "retry": {"limit": 5}}}


def changed_digest(request, component, digest):
    request["images"][component]["digest"] = digest
    return request


def tampered(registry):
    """A registry that returns other bytes for the server's index."""
    key = next(key for key in registry.blobs if key[0].endswith("trove-server") and key[1] == registry.digests["server"])
    registry.blobs[key] = registry.blobs[key].replace(b'"schemaVersion": 2', b'"schemaVersion": 2 ')
    return registry


if __name__ == "__main__":
    unittest.main()
