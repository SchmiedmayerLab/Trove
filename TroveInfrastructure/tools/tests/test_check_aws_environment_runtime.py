# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""In-memory operator fixtures. No command, file creation or credential lookup."""

from contextlib import contextmanager, redirect_stderr, redirect_stdout
from copy import deepcopy
import datetime
import hashlib
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, mock_open, patch

sys.path[:0] = [str(Path(__file__).resolve().parents[1]), str(Path(__file__).resolve().parent)]
import check_aws_environment_runtime as runtime
import setup_aws_environment as setup
import live_shapes
import test_setup_aws_environment as fixtures
import test_runtime_images

ISSUED_UID = "12345678-1234-1234-1234-123456789def"
JOB_UID = "12345678-1234-1234-1234-123456789aaa"
POD_UID = "12345678-1234-1234-1234-123456789bbb"
# The output of df -P -k with used and available kibibytes.
VOLUME = b"Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/nvme1n1 10218772 %d %d 3%% /var/lib/postgresql/data\n"


# The primary of keycloak-db is its second instance. Its first instance answers with a full volume and failed archiving.
PRIMARIES = {"trove-db": "trove-db-1", "keycloak-db": "keycloak-db-2"}


def timestamp(age):
    return (datetime.datetime.now(datetime.timezone.utc) - age).strftime("%Y-%m-%dT%H:%M:%SZ")


def backup(name, cluster, age, phase="completed", **spec):
    status = {"phase": phase} | ({"stoppedAt": timestamp(age - datetime.timedelta(minutes=5))} if phase == "completed" else {})
    spec = {"cluster": {"name": cluster}, "method": "plugin", "pluginConfiguration": {"name": "barman-cloud.cloudnative-pg.io"}} | spec
    value = item(name, kind="Backup", apiVersion="postgresql.cnpg.io/v1", spec=spec, status=status)
    digest = hashlib.sha256(name.encode()).hexdigest()
    value["metadata"].update(uid=f"{digest[:8]}-{digest[8:12]}-4{digest[13:16]}-8{digest[17:20]}-{digest[20:32]}",
                             creationTimestamp=timestamp(age))
    return value


def item(name, namespace="trove", **values):
    metadata = {"uid": fixtures.SERVING_UID, "name": name, "resourceVersion": "7"}
    if namespace:
        metadata["namespace"] = namespace
    return {"metadata": metadata, **values}


def resource(kind, name, attrs, **extra):
    return {"mode": "managed", "type": kind, "name": name, "instances": [{"attributes": attrs, **extra}]}


def filled(shape, value):
    """The value in a captured shape, with a null for every field of the shape that the value does not set."""
    if isinstance(shape, dict):
        value = value or {}
        return deepcopy({**value, **{key: filled(item, value.get(key)) for key, item in shape.items()}})
    if isinstance(shape, list) and shape and isinstance(shape[0], dict) and value:
        return [filled(shape[0], item) for item in value]
    return value


def stored_object(live):
    """A live object as kubernetes_manifest keeps it in the raw state. The `type` is not the provider's."""
    names = {key: live["metadata"][key] for key in ("name", "namespace")}
    return {"type": "object", "value": filled(live_shapes.STORED_ROOT, {
        "apiVersion": "argoproj.io/v1alpha1", "kind": "Application", "metadata": names, "spec": live["spec"]})}


def live_plugins(generation, name):
    plugins = deepcopy(live_shapes.CLUSTER_PLUGINS)
    if generation:
        plugins[0]["parameters"]["serverName"] = f"{name}-{generation}"
    return plugins


class Clock:
    """Time that passes only while setup waits. Each wait first applies the next change to the cluster."""

    def __init__(self, *changes):
        self.now, self.changes, self.waits = 0, list(changes), []

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds
        self.waits.append(seconds)
        if self.changes:
            self.changes.pop(0)()


class RuntimeTests(unittest.TestCase):
    directory = Path("/runtime-fixture")

    def setUp(self):
        self.files, self.archiving, self.archiving_queries, self.volumes, self.volume_commands = {}, {}, [], {}, []
        self.logs, self.patches = {}, []
        self.descriptor = self.directory / "site.json"
        candidate_path = self.directory / "candidate.json"
        self.oci = test_runtime_images.RuntimeImages()
        self.oci.build(mutate_config=lambda config: config["config"]["Labels"].update(
            {runtime.deploy_function.REVISION_LABEL: fixtures.REVISION}))
        candidate = setup.encode(dict(fixtures.candidate(), images=self.oci.candidate["images"]))
        registry = patch("urllib.request.OpenerDirector.open", side_effect=self.registry_read)
        self.requests = registry.start()
        self.addCleanup(registry.stop)
        self.files[candidate_path] = candidate

        def read(path):
            if path not in self.files:
                return self.read_other(path)
            return self.files[path]

        def record(directory, name, value=None):
            self.files[directory / name] = data = setup.encode(value or {})
            return {"path": name, "sha256": setup.sha(data)}

        for p in (patch.object(Path, "read_bytes", read), patch.object(fixtures, "evidence_file", record),
                  patch.object(setup, "GLOBAL_ROOT", self.directory / "ledger"),
                  patch("subprocess.run", side_effect=AssertionError("unexpected subprocess")),
                  patch.dict(os.environ, {}, clear=True)):
            p.start()
            self.addCleanup(p.stop)
        site = fixtures.descriptor(candidate_path)
        self.files[self.descriptor] = setup.encode(site)
        with patch("builtins.open", mock_open(read_data=candidate.decode())):
            self.e = setup.Environment(self.descriptor)
        self.fake = fixtures.FakeCommands(self.e)
        self.fake.env.update(AWS_ACCESS_KEY_ID="mock", AWS_SECRET_ACCESS_KEY="mock")
        self.fake.values.update(site["runtime_lifecycle"], recovery_policy=site["recovery_policy"],
                                archive_generation=site["site"]["archive_generation"],
                                certificate_secret_arn=fixtures.CERT_ARN)
        self.commands = runtime.Observations(self.e)
        self.commands.env = self.fake.env
        self.commands.run = Mock(side_effect=self.run_read)
        self.operator = setup.Setup(self.e, self.commands)
        self.operator.checked_tool = Mock(side_effect=lambda name: setup.TOOLS / name)
        self.plan_changes = {}
        self.service_account = fixtures.publisher_account()
        self.fake.state_versions["aws-cluster"] = None
        self.resources = []
        self.infrastructure_resources = []
        self.objects = {}
        self.config = self.e.work / "kubeconfig.json"
        self.files[self.config] = setup.encode({
            "apiVersion": "v1", "kind": "Config", "current-context": self.e.cluster,
            "clusters": [{"name": self.e.cluster, "cluster": {"server": self.fake.values["cluster_endpoint"],
                                                              "certificate-authority-data": "mock-ca"}}],
            "contexts": [{"name": self.e.cluster, "context": {"cluster": self.e.cluster, "user": self.e.role}}],
            "users": [{"name": self.e.role, "user": {"exec": {"apiVersion": "client.authentication.k8s.io/v1beta1",
                "command": "aws", "args": ["eks", "get-token", "--region", self.e.region,
                                           "--cluster-name", self.e.cluster, "--output", "json"]}}}]})
        self.proof = {"schema_version": 1, **{key: self.e.data[key] for key in runtime.SITE},
                      "credential_mode": "initialize", "keyrings": self.operator.credential_versions(setup.write_aws_secrets.KEYRINGS)}
        self.pin_proof()

    def read_other(self, path):
        raise FileNotFoundError

    def registry_read(self, request, timeout):
        self.assertEqual(timeout, runtime.deploy_function.TIMEOUT)
        url = request.full_url
        if url.startswith("https://ghcr.io/token?"):
            return io.BytesIO(b'{"token":"anonymous"}')
        self.assertRegex(url, r"^https://ghcr.io/v2/schmiedmayerlab/trove-[a-z-]+/(manifests|blobs)/sha256:[a-f0-9]{64}$")
        self.assertEqual(request.get_header("Authorization"), "Bearer anonymous")
        return io.BytesIO(self.oci.blobs[url.rsplit("/", 1)[1]])

    def node(self):
        node = item("one", None, status={"conditions": [{"type": "Ready", "status": "True"}],
                                        "nodeInfo": {"operatingSystem": "linux", "architecture": "amd64"}})
        node["metadata"]["labels"] = {"kubernetes.io/os": "linux", "kubernetes.io/arch": "amd64"}
        self.objects["nodes"] = [node]
        return node

    def pin_proof(self):
        path, _ = self.e.evidence_files["custody_proof"]
        self.files[path] = data = setup.encode(self.proof)
        self.e.evidence_files["custody_proof"] = (path, setup.sha(data))

    def run_read(self, *args, **kwargs):
        if args[:3] == (sys.executable, "-B", str(setup.TOOLS / "bootstrap_aws_certificate.py")):
            self.assertEqual(args[3], "plan")
            self.assertNotIn("--approve", args)
            self.assertEqual(args[args.index("--publisher-role-id") + 1], fixtures.ROLE_ID)
            tags = self.fake.certificate_tags
            registration = {key: tags[key] for key in ("ActiveGeneration", "ClusterUID", "ServingSecretUID", "ServingBootstrap")
                            if key in tags}
            result = {**{key: self.e.data[key] for key in runtime.SITE}, "plan_sha256": "c"*64,
                      "arn": fixtures.CERT_ARN, "generation": self.e.certificate["generation"], "cluster_uid": fixtures.CLUSTER_UID,
                      "publisher_role_id": fixtures.ROLE_ID, "publisher_role_arn": fixtures.ROLE_ARN,
                      "registration": registration, "intent": tags.get("BootstrapIntent"), "version": self.fake.certificate_version,
                      "fingerprint": self.e.certificate.get("leaf_sha256"),
                      runtime.SERVING: {"uid": fixtures.SERVING_UID, "resource_version": "31"} if registration else None,
                      runtime.ISSUED: {"uid": ISSUED_UID, "resource_version": "30"} if registration else None}
            if "--resume-intent" in args:
                result["intent_pending"] = args[args.index("--resume-intent") + 1]
            if "--first-use-job-uid" in args:
                self.assertEqual(args[args.index("--first-use-job-uid") + 1], JOB_UID)
                result["publication"] = {"job_uid": JOB_UID, "pod_uid": POD_UID,
                                         "job_resource_version": "7", "pod_resource_version": "7",
                                         "node_uid": fixtures.SERVING_UID, "node_platform": "linux/amd64"}
                result["publication"].update(self.plan_changes.get("publication", {}))
            return setup.encode(result | {k: v for k, v in self.plan_changes.items() if k != "publication"})
        if args[0] == "aws":
            service, operation = args[5:7]
            if operation == "get-object":
                self.assertEqual(args[-1], "/dev/stdout")
                key = args[args.index("--key") + 1]
                state = {"outputs": {name: {"value": value} for name, value in self.fake.values.items()},
                         "resources": self.infrastructure_resources}
                if key == setup.STATE_KEYS["aws-cluster"]:
                    state = {"resources": self.resources}
                return setup.encode(state) + setup.encode({"ETag": "etag", "VersionId": args[args.index("--version-id") + 1]})
            if operation == "list-clusters":
                return b'{"clusters":[]}'
            self.assertTrue(operation.startswith(("get-", "list-", "describe-")))
            result = self.fake.aws(*args[5:])
            if operation == "describe-secret":
                # Unlabelled versions are visible in the include-deprecated inventory.
                result["VersionIdsToStages"] = {key: labels for key, labels in result["VersionIdsToStages"].items() if labels}
            return setup.encode(result)
        if args[0] == "kubectl" and args[3] == "exec":
            self.assertEqual(args[1:3], ("--kubeconfig", str(self.config)))
            # CloudNativePG mounts the data volume, which holds PGDATA and the WAL, here in the postgres container.
            if args[-4:] == ("df", "-P", "-k", "/var/lib/postgresql/data"):
                self.assertEqual(args[3:10], ("exec", "--namespace", "trove", args[6], "-c", "postgres", "--"))
                self.volume_commands.append(args[6])
                return self.volumes.get(args[6], VOLUME % (300000, 9700000))
            self.assertEqual(args[-1], setup.archive_generation.ARCHIVING_QUERY)
            self.archiving_queries.append((args[6], args[-3]))
            return self.archiving.get(args[6], b"t\n")
        if args[0] == "kubectl" and args[3] == "logs":
            self.assertEqual((args[5:7], args[7]), (("--namespace", "trove"), "--container"))
            log = self.logs[args[4], args[8]]
            if isinstance(log, Exception):
                raise log
            return log.encode()
        if args[0] == "kubectl" and args[3] == "patch":
            self.assertEqual((args[4], args[6:10], args[10]), ("application", ("--namespace", "argocd", "--type", "merge"),
                                                               "--field-manager=trove-deployment"))
            app = next(app for app in self.objects["applications"] if app["metadata"]["name"] == args[5])
            body = setup.read_object(args[-1].encode())
            self.assertEqual(body.pop("metadata"), {"resourceVersion": app["metadata"]["resourceVersion"]})
            self.patches.append((args[5], body))
            app.update(body)
            return b""
        if args[0] == "kubectl":
            self.assertEqual(args[1:4], ("--kubeconfig", str(self.config), "get"))
            if args[4] == "--raw":
                base, _, plural = args[5].partition("/namespaces/")
                api = base.removeprefix("/apis/").removeprefix("/api/")
                if not plural:
                    api, plural = api.rsplit("/", 1)
                if plural.startswith("trove/serviceaccounts/"):
                    return setup.encode(self.objects["serviceaccounts"].get(plural.split("/")[-1], {}))
                plural = plural.split("/")[-1]
                kind = {"customresourcedefinitions": "CustomResourceDefinition", "statefulsets": "StatefulSet",
                        "replicasets": "ReplicaSet", "daemonsets": "DaemonSet", "ingresses": "Ingress",
                        "ingressroutes": "IngressRoute", "cronjobs": "CronJob", "objectstores": "ObjectStore"}.get(plural, plural[:-1].title())
                return setup.encode({"apiVersion": api, "kind": kind + "List", "metadata": {},
                                     "items": self.objects.get(plural, [])})
            if args[4] == "serviceaccount":
                self.assertEqual(args[5], runtime.PUBLISHER)
                return setup.encode(self.service_account)
            if args[4] == "secret":
                output = args[args.index("-o") + 1]
                if output == "jsonpath={.metadata.uid}":
                    return fixtures.SERVING_UID.encode()
                self.assertTrue(output.startswith("go-template="))
                self.assertNotIn(".data", output)
                self.assertNotIn("tls.key", output)
                prefix = f"v1|Secret|kubernetes.io/tls|trove|{args[5]}|"
                if args[5] == runtime.SERVING:
                    return (prefix + f"{fixtures.SERVING_UID}||{self.e.certificate['generation']}|"
                            + (self.fake.certificate_version or "")).encode()
                self.assertEqual(args[5], runtime.ISSUED)
                return (prefix + ISSUED_UID + "|||").encode()
        self.assertIn(args[0], ("dig", "kubectl"))
        return self.fake.run(*args)

    def observe(self, stage, phase="prepare", uid=None):
        path = self.config if stage in setup.CLUSTER_STAGES else None
        return runtime.observe(self.operator, stage, phase, path, first_use_job_uid=uid)

    def initialized(self):
        for name, before in self.proof["keyrings"].items():
            token = setup.write_aws_secrets.initialization_token(before["arn"])
            self.fake.versions[name] = token
            ledger = setup.GLOBAL_ROOT / f"{self.e.account}-{self.e.name}"
            reserved = {"phase": "reserved", "arn": before["arn"], "token": token, "record_id": "c"*32, "approval": "d"*64}
            self.files[ledger / f"custody-{name}"] = setup.encode(reserved)
            self.files[ledger / f"attempt-{'c'*32}-{name}"] = setup.encode(reserved)
            self.files[ledger / f"used-{'c'*32}"] = setup.encode({"approval": "d"*64})
            self.files[ledger / f"custody-{name}-write-started"] = setup.encode(dict(reserved, phase="write-started"))
            self.files[ledger / f"custody-{name}-confirmed"] = setup.encode(dict(reserved, phase="confirmed", current=token))

    def bootstrap(self):
        self.initialized()
        self.fake.state_versions["aws-cluster"] = "second"
        self.objects["customresourcedefinitions"] = [item("applications.argoproj.io", None)]
        self.resources.append(resource("helm_release", "argocd", {"name": "argocd", "namespace": "argocd", "status": "deployed"}))
        self.resources.append(resource("terraform_data", "initial_revision",
                                       {"input": self.e.revision, "output": self.e.revision}))

    def staged(self, issuing=False, *, inactive=False):
        self.bootstrap()
        self.objects["customresourcedefinitions"].extend(item(name, None) for name in
            ("ingressroutes.traefik.io", "certificates.cert-manager.io"))
        root = setup.configured_root_source(self.e.revision)
        root["kustomize"].update(setup.set_aws_revision.patch(
            self.e.revision, self.e.digests, self.e.validator)["spec"]["source"]["kustomize"], patches=[{"patch": "site"}])
        if inactive:
            del root["kustomize"]["commonAnnotations"]
        server_image = "ghcr.io/schmiedmayerlab/trove-server@sha256:" + "0"*64 if inactive else runtime.image(self.e)
        components = ["../components/consumers-closed", "../components/certificate-publication"]
        if issuing:
            components.append("../components/certificate-issuance")
        child = {"repoURL": root["repoURL"], "targetRevision": self.e.revision}
        apps = self.objects["applications"] = []
        for name, source in (("root-aws", root), ("apps", dict(child, path="TroveInfrastructure/apps/closed")),
                             ("infrastructure", dict(child, path="TroveInfrastructure/infrastructure/aws-dev",
                                                    kustomize={"images": [server_image], "components": components}))):
            apps.append(item(name, "argocd", spec={"source": source, "project": "trove", "destination": {
                "server": "https://kubernetes.default.svc", "namespace": "argocd" if name == "root-aws" else "trove"}},
                status={"sync": {"status": "Synced", "revision": self.e.revision}}))
        apps.append(item("traefik", "argocd", spec={"project": "trove",
            "destination": {"server": "https://kubernetes.default.svc", "namespace": "trove"},
            "sources": [{"chart": "traefik", "repoURL": "https://traefik.github.io/charts", "helm": {
            "valuesObject": {"deployment": {"enabled": False}, "service": {"enabled": False}}}}, child]}))
        apps[1]["spec"]["source"]["kustomize"] = {
            "images": [runtime.image(self.e, name) for name in setup.set_aws_revision.DIGESTS],
            "commonAnnotations": {"troveplatform.org/fhir-validator-identity": self.e.validator}}
        self.fake.root = apps[0]
        for app in apps[1:]:
            app["spec"]["syncPolicy"] = {"automated": {"prune": True, "selfHeal": True}, "retry": {"limit": 5},
                                         "syncOptions": ["ServerSideApply=true"]}
        self.fake.root["spec"]["syncPolicy"] = setup.normalize_source(live_shapes.STORED_ROOT["spec"]["syncPolicy"])
        marker = {"generation": self.e.certificate["generation"] if issuing else None, "ready": False,
                  "candidate": self.e.certificate_candidate() if issuing else None}
        self.resources.extend([resource("terraform_data", "certificate_activation", {"input": marker, "output": marker}, index_key=0),
                               resource("kubernetes_manifest", "root", {"object": stored_object(self.fake.root)})])
        env = {"TROVE_ENVIRONMENT": self.e.name, "TROVE_TLS_HOSTNAME": fixtures.HOST,
               "TROVE_TLS_SECRET_ARN": fixtures.CERT_ARN, "TROVE_TLS_ACTIVE_GENERATION": marker["generation"] or "disabled",
               "AWS_REGION": self.e.region}
        self.publisher = {"serviceAccountName": runtime.PUBLISHER, "restartPolicy": "Never", "containers": [{
            "name": "publish-certificate", "image": server_image, "imagePullPolicy": "Always",
            "command": ["./TroveServer", "publish-certificate"], "env": [{"name": k, "value": v} for k, v in env.items()]}]}
        self.publisher["volumes"] = [{"name": "issued-tls", "secret": {"secretName": runtime.ISSUED}}]
        self.publisher["containers"][0]["volumeMounts"] = [
            {"name": "issued-tls", "mountPath": "/var/run/trove/tls-issued/", "readOnly": True}]
        self.objects["cronjobs"] = [item(runtime.PUBLISHER, spec={"suspend": True, "schedule": "*/2 * * * *",
            "timeZone": "Etc/UTC", "concurrencyPolicy": "Forbid", "startingDeadlineSeconds": 60, "jobTemplate": {
            "spec": {"template": {"spec": self.publisher}, "backoffLimit": 0, "activeDeadlineSeconds": 720}}})]

    def register(self):
        generation = self.e.certificate["generation"]
        self.fake.certificate_tags.update(ActiveGeneration=generation, ClusterUID=fixtures.CLUSTER_UID,
            ServingSecretUID=fixtures.SERVING_UID, ServingBootstrap="empty",
            BootstrapIntent=f"registered:{generation}:{fixtures.CLUSTER_UID}:{fixtures.SERVING_UID}:empty")

    def test_initial_state_and_schema_consumed_by_setup(self):
        self.fake.state_versions["aws"] = None
        answer = self.observe("infrastructure")
        self.assertIsNone(answer["evidence"]["runtime_lifecycle"])
        with patch.object(self.commands, "run", side_effect=[b"tracked", setup.encode(answer)]), \
             patch.object(self.operator, "state_objects", return_value=answer["evidence"]["states"]), \
             patch.object(self.operator, "certificate_state", return_value=answer["evidence"]["certificate"]):
            self.assertEqual(self.operator.runtime_check("infrastructure"), answer["evidence"])
        for stage, phase in (("infrastructure", "verify"), ("refresh", "prepare")):
            with self.assertRaises(setup.Stop):
                self.observe(stage, phase)
        self.fake.state_versions["aws-cluster"] = "orphan"
        with self.assertRaises(setup.Stop):
            self.observe("infrastructure")

    def test_cli_returns_only_one_schema_v2_response(self):
        with patch.object(setup, "Environment", return_value=self.e), \
             patch.object(runtime, "Observations", return_value=self.commands), \
             redirect_stdout(io.StringIO()) as out, redirect_stderr(io.StringIO()) as error:
            self.assertEqual(runtime.main(["--descriptor", "site.json", "--stage", "refresh", "--phase", "prepare"]), 0)
        self.assertEqual(setup.read_object(out.getvalue()), self.observe("refresh"))
        self.assertEqual(error.getvalue(), "")

    def test_wrapper_and_applied_lifecycle(self):
        for stage in ("infrastructure", "refresh", "external-credentials", *setup.GITHUB_STAGES):
            self.assertEqual(self.observe(stage)["evidence"]["runtime_lifecycle"], self.e.data["runtime_lifecycle"])
        for wrong in (False, 1, None):
            self.fake.values["runtime_enabled"] = wrong
            with self.assertRaisesRegex(setup.Stop, "lifecycle"):
                self.observe("refresh")
        self.fake.env["AWS_CONFIG_FILE"] = "untrusted"
        with self.assertRaisesRegex(setup.Stop, "wrapper"):
            self.observe("refresh")

    def test_access_fence_and_invalid_state_identity(self):
        self.e.data["runtime_lifecycle"]["runtime_access_fenced"] = True
        with self.assertRaisesRegex(setup.Stop, "fence"):
            self.observe("infrastructure")
        with patch.object(self.commands, "run", return_value=b'{}{"VersionId":"another","ETag":"etag"}'):
            with self.assertRaisesRegex(setup.Stop, "immutable identity"):
                self.commands.state("aws", {"version": "one", "etag": "etag"})

    def test_missing_child_state_requires_live_absence(self):
        self.objects["customresourcedefinitions"] = [item("applications.argoproj.io", None)]
        for stage in ("infrastructure", "refresh", "credentials", "external-credentials", *setup.GITHUB_STAGES):
            self.observe(stage)
            for kind in ("pods", "jobs", "deployments", "ingresses", "cronjobs", "services", "applications"):
                namespace = "argocd" if kind == "applications" else "trove"
                leftover = item("root-aws" if kind == "applications" else "leftover", namespace, spec={})
                with self.subTest(stage=stage, kind=kind), patch.dict(self.objects, {kind: [leftover]}):
                    with self.assertRaises(setup.Stop):
                        self.observe(stage)
            with patch.dict(self.files, {self.config: b"{}"}), self.assertRaisesRegex(setup.Stop, "Kubeconfig"):
                self.observe(stage)
            with patch.dict(self.files), self.assertRaises(FileNotFoundError):
                del self.files[self.config]
                self.observe(stage)
            # A resource allowed in a managed, closed cluster is still untracked here.
            service = item("trove-db-rw", spec={"type": "ClusterIP"})
            with patch.dict(self.objects, {"services": [service]}), self.assertRaisesRegex(setup.Stop, "Untracked"):
                self.observe(stage)

    def test_state_or_certificate_race(self):
        original = self.operator.state_objects
        with patch.object(self.operator, "state_objects", side_effect=[original(), {}]):
            with self.assertRaisesRegex(setup.Stop, "changed"):
                self.observe("refresh")
        self.fake.certificate_tags["BootstrapIntent"] = "unconfirmed"
        with self.assertRaisesRegex(setup.Stop, "intent"):
            self.observe("refresh")
        self.register()
        self.fake.certificate_version = fixtures.CERT_VERSION
        with self.assertRaisesRegex(setup.Stop, "empty history"):
            self.observe("refresh")

    def test_empty_and_first_written_keyrings(self):
        before = deepcopy(self.files)
        evidence = self.observe("credentials")["evidence"]
        self.assertEqual(evidence["custody_evidence_sha256"], self.e.evidence("custody")[1])
        self.assertEqual(self.files, before)
        with self.assertRaisesRegex(setup.Stop, "Missing"):
            self.observe("credentials", "verify")
        self.initialized()
        self.observe("credentials", "verify")
        name = setup.write_aws_secrets.KEYRING
        self.fake.histories[name] = {"e"*32: [], self.fake.versions[name]: ["AWSCURRENT"]}
        with self.assertRaisesRegex(setup.Stop, "matching first write"):
            self.observe("credentials")

    def test_interrupted_write_is_never_confirmed_by_observer(self):
        self.initialized()
        name = setup.write_aws_secrets.KEYRING
        ledger = setup.GLOBAL_ROOT / f"{self.e.account}-{self.e.name}"
        del self.files[ledger / f"custody-{name}-confirmed"]
        before = deepcopy(self.files)
        self.observe("credentials")
        self.assertEqual(before, self.files)
        self.fake.versions[name] = None
        with self.assertRaisesRegex(setup.Stop, "previously written"):
            self.observe("credentials")

    def test_rehashed_wrong_proof_and_unrecorded_write(self):
        name = setup.write_aws_secrets.KEYRING
        self.proof["keyrings"][name]["arn"] += "x"
        self.pin_proof()
        with self.assertRaisesRegex(setup.Stop, "pre-write"):
            self.observe("credentials")
        self.fake.versions[name] = "c"*32
        with self.assertRaisesRegex(setup.Stop, "matching first write"):
            self.observe("credentials")

    def retained_custody(self):
        self.proof["credential_mode"] = self.e.data["credential_mode"] = "adopt"
        for name, pin in self.proof["keyrings"].items():
            self.fake.versions[name] = "b"*32
            pin.update(current="b"*32, versions={"b"*32: ["AWSCURRENT"]})
            self.e.custody_record["keyrings"][name] = {"arn": pin["arn"], "version": pin["current"]}
        self.pin_proof()

    def test_retained_custody_requires_the_current_pin_and_exact_history(self):
        self.retained_custody()
        name = setup.write_aws_secrets.KEYRINGS[-1]
        self.assertEqual(self.observe("credentials")["evidence"]["custody_evidence_sha256"], self.e.evidence("custody")[1])
        self.fake.histories[name] = {"b"*32: ["AWSCURRENT"], "a"*32: []}
        with self.assertRaisesRegex(setup.Stop, "pre-write"):
            self.observe("credentials")
        self.e.custody_record["keyrings"][name]["version"] = "d"*32
        with self.assertRaisesRegex(setup.Stop, "pin differs"):
            self.observe("credentials")

    def test_argocd_without_crds_and_closed_bootstrap_without_root(self):
        answer = self.observe("argocd")
        self.assertNotIn("root_uid", answer["evidence"])
        with self.assertRaisesRegex(setup.Stop, "Application API"):
            self.observe("argocd", "verify")
        self.bootstrap()
        self.observe("argocd", "verify")
        self.assertIsNone(self.observe("cluster-closed")["evidence"]["root_uid"])
        for stage, phase in (("cluster-closed", "verify"), ("candidate-staging", "prepare")):
            with self.assertRaisesRegex(setup.Stop, "Root absence"):
                self.observe(stage, phase)

    def barman_fixture(self):
        self.volumes["pod/keycloak-db-1"], self.archiving["pod/keycloak-db-1"] = VOLUME % (9000000, 1000000), b"f\n"
        bucket = f"trove-{self.e.name}-backups-example"
        self.fake.values.update(backup_bucket=bucket, artifact_bucket="artifacts")
        self.infrastructure_resources = [resource("aws_s3_bucket", "backups", {
            "id": bucket, "bucket": bucket, "arn": f"arn:aws:s3:::{bucket}", "region": self.e.region})]
        store = item("trove-backup", kind="ObjectStore", apiVersion="barmancloud.cnpg.io/v1", spec=deepcopy(live_shapes.OBJECT_STORE))
        store["spec"]["configuration"]["destinationPath"] = f"s3://{bucket}/databases"
        self.objects["objectstores"] = [store]
        generation = self.e.data["site"]["archive_generation"]
        clusters = self.objects["clusters"] = [item(name, spec={"plugins": live_plugins(generation, name)})
                                               for name in ("trove-db", "keycloak-db")]
        for cluster in clusters:
            cluster["metadata"]["creationTimestamp"] = timestamp(datetime.timedelta(days=30))
        self.objects["backups"] = [backup(f"{name}-daily-{day}", name, datetime.timedelta(days=day, hours=1))
                                   for name in ("trove-db", "keycloak-db") for day in (0, 1)]
        plugin = clusters[0]["spec"]["plugins"][0]
        accounts = self.objects["serviceaccounts"] = {}
        annotation = "eks.amazonaws.com/role-arn"
        for index, (cluster, uid) in enumerate(zip(clusters, (JOB_UID, POD_UID))):
            name = cluster["metadata"]["name"]
            cluster.update(kind="Cluster", apiVersion="postgresql.cnpg.io/v1", status={
                "currentPrimary": PRIMARIES[name], "systemID": f"{index + 7}" * 19,
                "conditions": [{"type": "ContinuousArchiving", "status": "True"}]})
            cluster["metadata"]["uid"] = uid
            role = f"arn:aws:iam::{self.e.account}:role/trove-{self.e.name}-{name}-backup"
            self.fake.values[name.replace("-", "_") + "_backup_role_arn"] = role
            cluster["spec"]["serviceAccountTemplate"] = {"metadata": {"annotations": {annotation: role}}}
            account = accounts[name] = item(name, kind="ServiceAccount", apiVersion="v1")
            account["metadata"].update(uid=f"00000000-0000-0000-0000-{index:012d}", annotations={annotation: role})
        return store, plugin, clusters, accounts

    def test_barman_generation_requires_both_exact_scoped_names(self):
        _, _, clusters, _ = self.barman_fixture()
        generation = "12345678-1234-4234-8234-123456789abc"
        self.e.data["site"]["archive_generation"] = generation
        self.fake.values["archive_generation"] = generation
        state = {"outputs": {key: {"value": value} for key, value in self.fake.values.items()},
                 "resources": self.infrastructure_resources}
        for cluster in clusters:
            name = cluster["metadata"]["name"]
            cluster["spec"]["plugins"] = live_plugins(generation, name)
        digest = runtime.barman_evidence(self.operator, self.config, state)
        self.assertRegex(digest, "^[a-f0-9]{64}$")
        for cluster in clusters:
            params = cluster["spec"]["plugins"][0]["parameters"]
            with patch.dict(params, serverName="trove-db-other"), self.assertRaises(setup.Stop):
                runtime.barman_evidence(self.operator, self.config, state)
            with patch.dict(params), self.assertRaises(setup.Stop):
                del params["serverName"]
                runtime.barman_evidence(self.operator, self.config, state)
        with patch.dict(state["outputs"]), self.assertRaises(setup.Stop):
            del state["outputs"]["archive_generation"]
            runtime.barman_evidence(self.operator, self.config, state)

    def test_barman_requires_working_archiving(self):
        _, _, clusters, _ = self.barman_fixture()
        state = {"outputs": {key: {"value": value} for key, value in self.fake.values.items()},
                 "resources": self.infrastructure_resources}
        runtime.barman_evidence(self.operator, self.config, state)
        self.assertEqual(set(self.archiving_queries), {("pod/trove-db-1", "trove"), ("pod/keycloak-db-2", "keycloak")})
        for cluster in clusters:
            name = cluster["metadata"]["name"]
            for change in ({"conditions": []}, {"conditions": [{"type": "ContinuousArchiving", "status": "False"}]}):
                with patch.dict(cluster["status"], change), self.assertRaisesRegex(setup.Stop, f"{name} does not archive"):
                    runtime.barman_evidence(self.operator, self.config, state)
            for answer in (b"f\n", b"\n"):
                with patch.dict(self.archiving, {f"pod/{PRIMARIES[name]}": answer}), self.assertRaisesRegex(setup.Stop, f"{name} does not archive"):
                    runtime.barman_evidence(self.operator, self.config, state)
            with patch.dict(cluster["status"], currentPrimary=None), self.assertRaisesRegex(setup.Stop, "no known primary"):
                runtime.barman_evidence(self.operator, self.config, state)

    def test_barman_requires_a_recent_base_backup_only_of_an_activated_site(self):
        self.barman_fixture()
        state = {"outputs": {key: {"value": value} for key, value in self.fake.values.items()},
                 "resources": self.infrastructure_resources}
        # The internal state of a first setup, a reset or a rebuild, before the first base backup of the new databases.
        self.assertIsNone(self.e.activation_record)
        with patch.dict(self.objects, backups=[]):
            runtime.barman_evidence(self.operator, self.config, state)
            self.assertEqual(sorted(set(self.volume_commands)), ["pod/keycloak-db-2", "pod/trove-db-1"])
            with patch.object(self.e, "activation_record", {"data_authority": {"mode": "fresh-empty"}}), \
                    self.assertRaisesRegex(setup.Stop, "no base backup from the last 26 hours"):
                runtime.barman_evidence(self.operator, self.config, state)

    def test_barman_requires_a_recent_base_backup_and_free_volume_space(self):
        self.barman_fixture()
        state = {"outputs": {key: {"value": value} for key, value in self.fake.values.items()},
                 "resources": self.infrastructure_resources}
        self.e.activation_record = {"data_authority": {"mode": "fresh-empty"}}
        generation = self.e.data["site"]["archive_generation"]

        def observe():
            return runtime.barman_evidence(self.operator, self.config, state)

        def labelled(value, generation=generation):
            value["metadata"]["labels"] = {"troveplatform.org/archive-generation": generation}
            return value

        observe()
        self.assertEqual(sorted(set(self.volume_commands)), ["pod/keycloak-db-2", "pod/trove-db-1"])
        hours = datetime.timedelta(hours=1)
        minutes = datetime.timedelta(minutes=1)
        for name in ("trove-db", "keycloak-db"):
            backups = [value for value in self.objects["backups"] if value["spec"]["cluster"]["name"] != name]
            stale = backup(f"{name}-old", name, 50 * hours)
            future = backup(f"{name}-future", name, hours)
            future["status"]["stoppedAt"] = timestamp(-hours)
            reversed_times = backup(f"{name}-reversed", name, hours)
            reversed_times["status"]["stoppedAt"] = timestamp(2 * hours)
            tied_failed, tied_done = backup(f"{name}-tied-failed", name, hours, "failed"), backup(f"{name}-tied-done", name, hours)
            tied_done["metadata"]["creationTimestamp"] = tied_failed["metadata"]["creationTimestamp"]
            cases = [
                # Backups created at the same time have no order, so a failure among them counts in either list order.
                ([tied_done, tied_failed], setup.Stop, f"{name}-tied-failed, failed"),
                ([tied_failed, tied_done], setup.Stop, f"{name}-tied-failed, failed"),
                # A recent backup with another method or plugin, or of another generation, does not count.
                ([stale, backup(f"{name}-snapshot", name, hours, method="volumeSnapshot")],
                 setup.Stop, f"{name} has no base backup from the last 26 hours"),
                ([stale, backup(f"{name}-unnamed", name, hours, pluginConfiguration=None)], setup.Stop, f"{name} has no base backup"),
                ([stale, backup(f"{name}-other", name, hours, pluginConfiguration={"name": "other.example.org"})],
                 setup.Stop, f"{name} has no base backup"),
                ([stale, backup(f"{name}-options", name, hours, pluginConfiguration={
                    "name": "barman-cloud.cloudnative-pg.io", "parameters": {"barmanObjectName": "other"}})], setup.Stop, "no base backup"),
                ([stale, labelled(backup(f"{name}-earlier", name, hours), "30000000-0000-4000-8000-000000000003")],
                 setup.Stop, f"{name} has no base backup"),
                # A kept database wrote its backups before the first one of the reset or restore to the earlier archive.
                ([backup(f"{name}-kept", name, 2 * hours), labelled(backup(f"{name}-reset", name, hours, "running"))],
                 setup.Running, f"running base backup of the database {name}"),
                # A time in the future or an end before the creation is refused.
                ([stale, future], setup.Stop, f"base backup {name}-future of the database {name} reports no valid time"),
                ([stale, labelled(backup(f"{name}-ahead", name, -10 * minutes, "running"))], setup.Stop, "no valid time"),
                ([stale, reversed_times], setup.Stop, f"{name}-reversed of the database {name} ended before it was created"),
                # The scheduled backups stopped two days ago.
                ([backup(f"{name}-old", name, 50 * hours)], setup.Stop, f"{name} has no base backup from the last 26 hours"),
                # The newest scheduled backup failed, also when an earlier one is recent.
                ([backup(f"{name}-earlier", name, 3 * hours), backup(f"{name}-new", name, hours, "failed")],
                 setup.Stop, f"base backup of the database {name}, {name}-new, failed"),
                ([backup(f"{name}-new", name, hours, "walArchivingFailing")], setup.Stop, f"{name}-new, failed"),
                # Every phase that is neither unfinished nor completed counts as a failure.
                ([backup(f"{name}-earlier", name, 3 * hours), backup(f"{name}-new", name, hours, "invalid backup definition")],
                 setup.Stop, f"{name}-new, failed"),
                # A backup that cannot report its end, as while the database pod has no Kubernetes API, does not wait forever.
                ([backup(f"{name}-stuck", name, 50 * hours, "running")], setup.Stop, f"{name}-stuck, has not ended in 26 hours"),
                # A completed backup without an end time does not count.
                ([backup(f"{name}-done", name, hours) | {"status": {"phase": "completed"}}], setup.Stop, "no base backup"),
                # A new cluster waits for its first backup.
                ([backup(f"{name}-first", name, hours, "running")], setup.Running, f"running base backup of the database {name}"),
            ]
            for own, error, message in cases:
                with self.subTest(database=name, backups=[value["metadata"]["name"] for value in own]), \
                        patch.dict(self.objects, backups=backups + own), self.assertRaisesRegex(error, message):
                    observe()
            # A recent backup of an earlier cluster with the same name does not count for a cluster created after it.
            cluster = next(value for value in self.objects["clusters"] if value["metadata"]["name"] == name)
            with patch.dict(cluster["metadata"], creationTimestamp=timestamp(hours / 2)), \
                    self.assertRaisesRegex(setup.Stop, f"{name} has no base backup"):
                observe()
            # The day's backup is still running, and yesterday's is recent.
            with patch.dict(self.objects, backups=backups + [backup(f"{name}-done", name, 25 * hours),
                                                             backup(f"{name}-now", name, hours, "running")]):
                observe()
            # The completed first backup of the reset or restore, and a later scheduled one, count. A time within the
            # clock difference is accepted.
            with patch.dict(self.objects, backups=backups + [backup(f"{name}-kept", name, 30 * hours),
                                                             labelled(backup(f"{name}-reset", name, 3 * hours)),
                                                             backup(f"{name}-daily", name, 2 * hours)]):
                observe()
            # A database of a reset or restore needs the base backup that was started under the generation. One with another
            # method does not mark where the generation begins.
            with patch.dict(self.e.activation_record["data_authority"], mode="retained-restored"):
                others = [labelled(deepcopy(value)) for value in backups]
                snapshot = labelled(backup(f"{name}-reset", name, 3 * hours, method="volumeSnapshot"))
                for own in ([backup(f"{name}-daily", name, 2 * hours)], [snapshot, backup(f"{name}-daily", name, 2 * hours)]):
                    with self.subTest(database=name, retained=[value["metadata"]["name"] for value in own]), \
                            patch.dict(self.objects, backups=others + own), \
                            self.assertRaisesRegex(setup.Stop, f"{name} has no base backup that the reset or restore started"):
                        observe()
                with patch.dict(self.objects, backups=others + [labelled(backup(f"{name}-reset", name, 3 * hours)),
                                                                 backup(f"{name}-daily", name, 2 * hours)]):
                    observe()
                # The labelled backup of an earlier cluster with the same name does not count for a cluster created after it.
                with patch.dict(cluster["metadata"], creationTimestamp=timestamp(2 * hours)), \
                        patch.dict(self.objects, backups=others + [labelled(backup(f"{name}-reset", name, 3 * hours)),
                                                                   backup(f"{name}-daily", name, hours)]), \
                        self.assertRaisesRegex(setup.Stop, f"{name} has no base backup that the reset or restore started"):
                    observe()
            slightly_ahead = backup(f"{name}-ahead", name, minutes)
            slightly_ahead["status"]["stoppedAt"] = timestamp(-2 * minutes)
            with patch.dict(self.objects, backups=backups + [slightly_ahead]):
                observe()
            for used, available in ((8000000, 2000000), (10000000, 0)):
                with self.subTest(database=name, used=used), patch.dict(self.volumes, {f"pod/{PRIMARIES[name]}": VOLUME % (used, available)}), \
                        self.assertRaisesRegex(setup.Stop, f"volume of the database {name} is (80|100) percent full"):
                    observe()
            for answer in (b"", b"df: /var/lib/postgresql/data: No such file or directory\n", VOLUME % (0, 0)):
                with patch.dict(self.volumes, {f"pod/{PRIMARIES[name]}": answer}), self.assertRaisesRegex(setup.Stop, "reports no usage"):
                    observe()
            with patch.dict(self.volumes, {f"pod/{PRIMARIES[name]}": VOLUME % (7900000, 2100000)}):
                observe()

    def test_an_unreconciled_application_names_its_degraded_resources(self):
        cluster = {"kind": "Cluster", "name": "keycloak-db", "health": {"status": "Degraded", "message": "Backup failed"}}
        healthy = {"kind": "Deployment", "name": "keycloak", "health": {"status": "Healthy", "message": "ready"}}
        self.assertEqual(runtime.degraded_resources({"resources": [healthy, cluster]}), " Degraded Cluster keycloak-db: Backup failed")
        self.assertEqual(runtime.degraded_resources({"resources": [cluster] * 5}).count("Degraded Cluster"), 3)
        for status in ({}, {"resources": None}, {"resources": [healthy, {"kind": "Secret"}, "text"]}):
            self.assertEqual(runtime.degraded_resources(status), "")

    def test_barman_requires_fresh_exact_protected_configuration(self):
        store, plugin, clusters, accounts = self.barman_fixture()
        state = {"outputs": {key: {"value": value} for key, value in self.fake.values.items()},
                 "resources": self.infrastructure_resources}

        def observe():
            return runtime.barman_evidence(self.operator, self.config, state)

        self.assertRegex(observe(), "^[a-f0-9]{64}$")
        for obj in (store, *clusters, *accounts.values()):
            for field in ("kind", "apiVersion"):
                with self.subTest(field=field, kind=obj["kind"]), patch.dict(obj), self.assertRaises(setup.Stop):
                    del obj[field]
                    observe()
        for cluster in clusters:
            name = cluster["metadata"]["name"]
            other = next(account for key, account in accounts.items() if key != name)
            for meta in (cluster["spec"]["serviceAccountTemplate"]["metadata"], accounts[name]["metadata"]):
                for annotations in ({}, other["metadata"]["annotations"]):
                    with patch.dict(meta, annotations=annotations), self.assertRaises(setup.Stop):
                        observe()
            with patch.dict(accounts), self.assertRaises(setup.Stop):
                del accounts[name]
                observe()
        original = self.commands.run.side_effect
        def replaced(*args):
            result = original(*args)
            if args[-1].endswith("/serviceaccounts/trove-db"):
                accounts["trove-db"]["metadata"]["uid"] = ISSUED_UID
            return result
        # patch.object cannot restore the side effect of a Mock, which is no attribute of its own.
        self.commands.run.side_effect = replaced
        try:
            with self.assertRaisesRegex(setup.Stop, "changed"):
                observe()
        finally:
            self.commands.run.side_effect = original
        accounts["trove-db"]["metadata"]["uid"] = "00000000-0000-0000-0000-000000000000"
        self.assertRegex(observe(), "^[a-f0-9]{64}$")
        for target, change in (
                (store, {"kind": "Other"}), (store["metadata"], {"namespace": "other"}),
                (store["metadata"], {"deletionTimestamp": "now"}), (store["metadata"], {"resourceVersion": ""}),
                (store["spec"], {"retentionPolicy": None}), (store["spec"], {"retentionPolicy": "7d"}),
                (store["spec"]["configuration"], {"destinationPath": "s3://wrong/databases"}),
                (store["spec"]["configuration"], {"s3Credentials": {"inheritFromIAMRole": 1}}),
                (store["spec"]["configuration"], {"endpointURL": "other"}),
                (clusters[0]["spec"], {"backup": {"retentionPolicy": "1d"}}),
                (store["spec"]["instanceSidecarConfiguration"], {"retentionPolicyIntervalSeconds": 60}),
                (store["spec"]["instanceSidecarConfiguration"], {"logLevel": "debug"}),
                (plugin, {"enabled": False}), (plugin, {"isWALArchiver": False}), (plugin["parameters"], {"barmanObjectName": "other"})):
            with self.subTest(change=change), patch.dict(target, change), self.assertRaises(setup.Stop):
                observe()
        changed = deepcopy(store)
        changed["metadata"]["uid"] = ISSUED_UID
        observed = {c["metadata"]["name"]: c for c in clusters}
        backups = {value["metadata"]["name"]: value for value in self.objects["backups"]}
        with patch.object(runtime, "inventory", side_effect=[{"trove-backup": store}, observed, backups,
                                                             {"trove-backup": changed}, observed, backups]), \
                self.assertRaisesRegex(setup.Stop, "Archive identity or configuration changed"):
            observe()

    def test_wrong_cluster_config_rejected_before_kubectl(self):
        self.files[self.config] = self.files[self.config].replace(b"mock-ca", b"other-ca")
        with self.assertRaisesRegex(setup.Stop, "Kubeconfig"):
            self.observe("argocd")
        self.assertFalse(any(call.args[0] == "kubectl" for call in self.commands.run.call_args_list))

    def test_incomplete_or_untyped_list(self):
        original = {"apiVersion": "v1", "kind": "PodList", "metadata": {}, "items": []}
        for change in ({"kind": "List"}, {"items": {}}, {"metadata": {"continue": "more"}},
                       {"metadata": {"remainingItemCount": 1}}, {"items": [item("pod", "outside")]}):
            with self.subTest(change=change), patch.object(self.commands, "run", return_value=setup.encode(original | change)):
                with self.assertRaises(setup.Stop):
                    runtime.inventory(self.operator, self.config, "v1", "Pod", "pods")

    def test_lingering_consumers_block_even_before_root_creation(self):
        self.bootstrap()
        self.objects["customresourcedefinitions"].append(item("ingressroutes.traefik.io", None))
        for plural in ("jobs", "pods", "ingresses", "ingressroutes", "deployments", "services", "cronjobs"):
            with self.subTest(plural=plural), patch.dict(self.objects, {plural: [item("leftover", spec={})]}):
                with self.assertRaises(setup.Stop):
                    self.observe("cluster-closed")

    def test_closed_root_before_staging_permits_only_inactive_publisher(self):
        self.staged(inactive=True)
        self.observe("cluster-closed", "verify")
        self.observe("candidate-staging")
        cron = self.objects["cronjobs"][0]
        container = self.publisher["containers"][0]
        for obj, changes in ((cron["spec"], {"suspend": False}), (cron, {"status": {"active": [{}]}}),
                             (cron, {"status": {"lastScheduleTime": "2026-01-01T00:00:00Z"}}),
                             (container, {"image": runtime.image(self.e)}), (container, {"args": ["--first-use"]}),
                             (container["env"][3], {"value": self.e.certificate["generation"]}),
                             (self.objects, {"jobs": [item("attempt", spec={"template": {"spec": self.publisher}})]}),
                             (self.objects, {"pods": [item("attempt", spec=self.publisher)]}),
                             (cron["spec"]["jobTemplate"]["spec"], {"activeDeadlineSeconds": 300}),
                             (self.publisher, {"activeDeadlineSeconds": 300})):
            with self.subTest(fields=list(changes)), patch.dict(obj, changes), self.assertRaises(setup.Stop):
                self.observe("candidate-staging")
        with self.assertRaisesRegex(setup.Stop, "immutable candidate"):
            self.observe("candidate-staging", "verify")

    def test_the_saved_root_names_the_live_root_and_its_applied_spec(self):
        self.staged()
        self.assertEqual(self.observe("candidate-staging", "verify")["evidence"]["root_uid"], fixtures.SERVING_UID)
        saved = runtime.resource({"resources": self.resources}, "kubernetes_manifest", "root")["object"]
        self.assertIsNone(saved["metadata"]["uid"])
        spec, live = saved["spec"], self.fake.root["spec"]
        for values, change in ((saved["metadata"], {"name": "root-other"}), (saved["metadata"], {"namespace": "trove"}),
                               (spec["source"]["kustomize"], {"patches": [{"patch": "other"}]}),
                               (spec["source"]["kustomize"], {"patches": None}),
                               (live["source"]["kustomize"], {"patches": [{"patch": "other"}]}),
                               (live, {"ignoreDifferences": [{"kind": "Application", "jsonPointers": ["/spec"]}]}),
                               (live, {"project": "default"}), (live["syncPolicy"], {"syncOptions": []}),
                               (live["syncPolicy"], {"retry": {"limit": 1}})):
            with self.subTest(change=change), patch.dict(values, change), self.assertRaisesRegex(setup.Stop, "applied specification differs"):
                self.observe("candidate-staging", "verify")
        # A pause and a deployment change these fields after the apply.
        for values, change in ((live["syncPolicy"], {"automated": {"enabled": False, "prune": True, "selfHeal": True}}),
                               (live, {"syncPolicy": {key: value for key, value in live["syncPolicy"].items() if key != "automated"}}),
                               (spec["source"], {"targetRevision": "b" * 40}),
                               (spec["source"]["kustomize"], {"commonAnnotations": None})):
            with self.subTest(change=change), patch.dict(values, change):
                self.observe("candidate-staging", "verify")
        # A root that was created again shows another UID in the evidence, which setup compares.
        with patch.dict(self.fake.root["metadata"], uid=JOB_UID):
            self.assertEqual(self.observe("candidate-staging", "verify")["evidence"]["root_uid"], JOB_UID)

    def test_a_closed_site_keeps_only_finished_hook_and_restore_jobs(self):
        self.staged()
        jobs, pods = [], []
        prefixes = "trove-restore-reconcile-", "trove-database-operator-restore-"
        for index, name in enumerate((*runtime.HOOKS, *(prefix + "x7k2p" for prefix in prefixes))):
            uid = f"00000000-0000-0000-0000-{index:012d}"
            spec = {"serviceAccountName": name, "containers": [{"name": name, "image": "ghcr.io/schmiedmayerlab/trove-server"}]}
            # The status of a finished Job on the development environment, without its times and messages.
            job = item(name, spec={"template": {"spec": spec}}, status={
                "ready": 0, "succeeded": 1, "terminating": 0, "uncountedTerminatedPods": {}, "conditions": [
                    {"type": "SuccessCriteriaMet", "status": "True"}, {"type": "Complete", "status": "True"}]})
            job["metadata"].update(uid=uid, **({"annotations": {"argocd.argoproj.io/hook": "Sync"}} if name in runtime.HOOKS
                                               else {"generateName": prefixes[index - 2]}))
            pod = item(name + "-pod", spec=spec, status={"phase": "Succeeded"})
            pod["metadata"]["ownerReferences"] = [{"controller": True, "kind": "Job", "name": name, "uid": uid}]
            jobs.append(job)
            pods.append(pod)
        self.objects.update(jobs=jobs, pods=pods)
        self.observe("candidate-staging", "verify")
        for job, pod in zip(jobs, pods):
            name = job["metadata"]["name"]
            failed = {"failed": 1, "conditions": [{"type": "Failed", "status": "True"}]}
            with patch.dict(job, status=failed), patch.dict(pod["status"], phase="Failed"):
                self.observe("candidate-staging", "verify")
            for values, change, message in (
                    (job["status"], {"active": 1}, "Job"), (job["status"], {"terminating": 1}, "Job"),
                    (job["status"], {"conditions": []}, "Job"),
                    (job["status"], {"conditions": [{"type": "Complete", "status": "False"}]}, "Job"),
                    (job["metadata"], {"ownerReferences": [{"kind": "CronJob", "name": "other"}]}, "Job"),
                    (job["metadata"], {"annotations": {}, "generateName": "other-"}, "Job"),
                    (job["metadata"], {"name": name + "-other"}, "Job"),
                    (pod["status"], {"phase": "Running"}, "Consumer|consumer Pod"),
                    (pod["metadata"], {"ownerReferences": []}, "Consumer|consumer Pod")):
                with self.subTest(job=name, change=change), patch.dict(values, change), \
                     self.assertRaisesRegex(setup.Stop, message):
                    self.observe("candidate-staging", "verify")

    def publisher_job(self, index, *, failed=False, **status):
        """A Job of the publisher's schedule and its Pod, as the public site left them."""
        cron, = self.objects["cronjobs"]
        cron["metadata"]["uid"] = POD_UID
        name, uid = f"{runtime.PUBLISHER}-{index}", f"00000000-0000-0000-0001-{index:012d}"
        spec = deepcopy(self.publisher)
        # The earlier candidate and the active generation.
        spec["containers"][0].update(image="ghcr.io/schmiedmayerlab/trove-server@sha256:" + "e" * 64)
        conditions = [("FailureTarget", "True"), ("Failed", "True")] if failed else [("SuccessCriteriaMet", "True"), ("Complete", "True")]
        job = item(name, spec={"template": {"spec": spec}}, status={
            "failed" if failed else "succeeded": 1, "ready": 0, "terminating": 0, "uncountedTerminatedPods": {},
            "conditions": [{"type": kind, "status": value} for kind, value in conditions], **status})
        job["metadata"].update(uid=uid, ownerReferences=[{"controller": True, "kind": "CronJob", "name": runtime.PUBLISHER, "uid": POD_UID}])
        pod = item(name + "-x7k2p", spec=spec, status={"phase": "Failed" if failed else "Succeeded"})
        pod["metadata"]["ownerReferences"] = [{"controller": True, "kind": "Job", "name": name, "uid": uid}]
        self.objects.setdefault("jobs", []).append(job)
        self.objects.setdefault("pods", []).append(pod)
        return job, pod

    def test_a_closed_site_keeps_the_finished_publisher_jobs_of_the_public_site(self):
        for issuing, checks in ((False, (("candidate-staging", "verify"), ("certificate-issuance", "prepare"))),
                                (True, (("certificate-issuance", "verify"),))):
            self.resources, self.objects = [], {}
            self.retained_site(issuing)
            job, pod = self.publisher_job(1)
            for index in (2, 3, 4):
                self.publisher_job(index, failed=True)
            for stage, phase in checks:
                self.assertEqual(self.observe(stage, phase)["evidence"]["consumer_gate"], "closed")
                for values, change in (
                        (job["status"], {"active": 1}), (job["status"], {"terminating": 1}), (job["status"], {"conditions": []}),
                        (job["metadata"]["ownerReferences"][0], {"uid": JOB_UID}), (job["metadata"]["ownerReferences"][0], {"name": "other"}),
                        (job["metadata"], {"ownerReferences": []}), (job["spec"]["template"]["spec"], {"serviceAccountName": "other"}),
                        (pod["status"], {"phase": "Running"}), (pod["metadata"], {"ownerReferences": []})):
                    with self.subTest(stage=stage, phase=phase, change=change), patch.dict(values, change), \
                         self.assertRaisesRegex(setup.Settling, "Unexpected (consumer Pod|Job) remains"):
                        self.observe(stage, phase)

    def test_a_closed_site_keeps_the_backup_alert_and_its_jobs(self):
        self.retained_site(False)
        template = {"serviceAccountName": "trove-backup-alert", "containers": [
            {"name": "check", "image": "public.ecr.aws/aws-cli/aws-cli@sha256:" + "d" * 64, "command": ["/usr/bin/python3"]}]}
        schedule = "00000000-0000-0000-0002-000000000001"
        cron = item("trove-backup-alert", spec={"jobTemplate": {"spec": {"template": {"spec": deepcopy(template)}}}})
        cron["metadata"]["uid"] = schedule
        job = item("trove-backup-alert-1", spec={"template": {"spec": deepcopy(template)}}, status={"active": 1})
        job["metadata"].update(uid=JOB_UID, ownerReferences=[
            {"controller": True, "kind": "CronJob", "name": "trove-backup-alert", "uid": schedule}])
        pod = item("trove-backup-alert-1-x7k2p", spec=deepcopy(template), status={"phase": "Running"})
        pod["metadata"]["ownerReferences"] = [{"controller": True, "kind": "Job", "name": "trove-backup-alert-1", "uid": JOB_UID}]
        self.objects["cronjobs"].append(cron)
        self.objects.setdefault("jobs", []).append(job)
        self.objects.setdefault("pods", []).append(pod)
        self.assertEqual(self.observe("candidate-staging", "verify")["evidence"]["consumer_gate"], "closed")
        for values, change, refusal, message in (
                (cron["spec"]["jobTemplate"]["spec"]["template"]["spec"], {"serviceAccountName": "trove-artifact-backup"},
                 setup.Stop, "Unexpected backup identity"),
                (cron["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0],
                 {"image": "ghcr.io/schmiedmayerlab/trove-server@sha256:" + "e" * 64}, setup.Stop, "Consumer or publisher remains"),
                (job["spec"]["template"]["spec"], {"serviceAccountName": "other"}, setup.Settling, "Unexpected Job remains"),
                (job["metadata"]["ownerReferences"][0], {"uid": POD_UID}, setup.Settling, "Unexpected Job remains"),
                (pod["spec"], {"serviceAccountName": "trove-artifact-backup"}, setup.Settling, "Unexpected consumer Pod remains"),
                (pod["metadata"], {"ownerReferences": []}, setup.Settling, "Unexpected consumer Pod remains")):
            with self.subTest(change=change), patch.dict(values, change), self.assertRaisesRegex(refusal, message):
                self.observe("candidate-staging", "verify")

    def retained_site(self, issuing):
        """The closed site of an active certificate."""
        self.operator.verify_certificate = Mock()
        self.e.certificate["first_use_job"] = "removed-by-the-fixture"
        self.retained(issuing=issuing)
        if issuing:
            self.objects["certificates"] = [item("trove-main-tls-cert", spec={
                "secretName": runtime.ISSUED, "commonName": fixtures.HOST, "dnsNames": [fixtures.HOST],
                "issuerRef": {"group": "cert-manager.io", "kind": "ClusterIssuer", "name": "letsencrypt-prod"}})]

    def test_a_site_that_closes_settles_while_the_public_workloads_end(self):
        self.retained_site(False)
        job, pod = self.publisher_job(1, active=1, conditions=[])
        pod["status"]["phase"] = "Running"
        cron, = self.objects["cronjobs"]
        cron["status"] = {"active": [{}]}
        initializing = item("trove-db-1-initdb", spec={"template": {"spec": {"serviceAccountName": "trove-db", "containers": []}}})
        initializing["metadata"]["ownerReferences"] = [{"controller": True, "kind": "Cluster", "name": "trove-db", "uid": JOB_UID}]
        self.objects["jobs"].append(initializing)
        cleanup = item("trove-artifact-cleanup", spec={"suspend": False})
        self.objects["cronjobs"].append(cleanup)
        self.objects["deployments"] = [item("traefik", spec={})]
        self.objects["services"] = [item("traefik", spec={"type": "LoadBalancer"})]
        self.objects["ingressroutes"] = [item("auth-ingress", spec={"routes": []})]

        def finish():
            job["status"] = {"succeeded": 1, "conditions": [{"type": "Complete", "status": "True"}]}
            pod["status"]["phase"] = "Succeeded"

        clock, output, refusal = self.wait(
            "candidate-staging",
            lambda: cron.pop("status"),
            lambda: self.objects.update(deployments=[], ingressroutes=[]),
            lambda: self.objects.update(services=[]),
            lambda: self.objects["cronjobs"].remove(cleanup),
            finish,
            lambda: self.objects["jobs"].remove(initializing))
        self.assertIsNone(refusal, output)
        self.assertEqual([line.partition(" s: ")[2] for line in output.splitlines()], [
            "A certificate publication is running.", "Consumer controller or route remains: IngressRoute auth-ingress, Deployment traefik.",
            "Consumer Service remains: traefik.",
            "Unexpected scheduled consumer.", "Unexpected Job remains: trove-certificate-publisher-1.",
            "Unexpected Job remains: trove-db-1-initdb."])

    def test_what_blocks_the_closed_site_is_refused_and_named_before_it_closes(self):
        """`require_closable` and the closed site use the same rules."""
        self.retained_site(False)
        self.publisher_job(1)
        self.publisher_job(2, failed=True)
        cron, = self.objects["cronjobs"]

        def named(*items):
            return {value["metadata"]["name"]: value for value in items}

        def owned(name, kind, parent):
            value = item(name, spec={"template": {"spec": {"containers": []}}})
            value["metadata"]["ownerReferences"] = [{"controller": True, "kind": kind, "name": parent, "uid": JOB_UID}]
            return value

        hook = item("keycloak-config-cli", spec={})
        hook["metadata"]["annotations"] = {"argocd.argoproj.io/hook": "Sync"}
        restore = item("trove-restore-reconcile-bcdfg", spec={})
        restore["metadata"]["generateName"] = "trove-restore-reconcile-"
        healthy = {
            "Cluster": named(item("trove-db"), item("keycloak-db")),
            "Service": named(item("trove-db-rw", spec={"type": "ClusterIP"}), item("traefik", spec={"type": "LoadBalancer"}), item("keycloak")),
            "Deployment": named(item("trove-server"), item("traefik")), "StatefulSet": {}, "DaemonSet": {},
            "CronJob": named(cron, item("trove-artifact-backup"), item("trove-artifact-cleanup")),
            "Job": named(*self.objects["jobs"], hook, restore, owned("trove-artifact-backup-1", "CronJob", "trove-artifact-backup"),
                         # `kubectl create job --from=cronjob/...` makes the schedule the controller of a manual copy.
                         owned("artifact-backup-manual", "CronJob", "trove-artifact-backup"),
                         owned("trove-artifact-cleanup-1", "CronJob", "trove-artifact-cleanup")),
            "ReplicaSet": named(owned("trove-server-5d", "Deployment", "trove-server")), "Ingress": {},
            "IngressRoute": named(item("auth-ingress")),
            "Pod": named(*self.objects["pods"], owned("trove-server-1", "ReplicaSet", "trove-server"), owned("trove-db-1", "Cluster", "trove-db"))}
        self.assertEqual(healthy.keys(), set(runtime.CLOSABLE.values()))
        managed = [("Service", "keycloak"), ("IngressRoute", "auth-ingress"), ("Deployment", "trove-server"), ("CronJob", runtime.PUBLISHER), ("CronJob", "trove-artifact-backup"),
                   ("CronJob", "trove-artifact-cleanup")]
        apps = [item(app, "argocd", status={"resources": [{"kind": kind, "name": name, "namespace": "trove"} for kind, name in pairs]})
                for app, pairs in (("apps", managed), ("traefik", [("Service", "traefik"), ("Deployment", "traefik")]))] + [item("other", "argocd")]
        runtime.require_closable(apps, healthy)
        self.objects["customresourcedefinitions"].append(item("clusters.postgresql.cnpg.io", None))
        finished = {"succeeded": 1, "conditions": [{"type": "Complete", "status": "True"}]}
        for kind, plural, extra in (
                ("Cluster", "clusters", item("trove-db-side", spec={})), ("Service", "services", item("mine", spec={"type": "ClusterIP"})),
                ("Job", "jobs", item("manual-check", spec={"template": {"spec": {"containers": []}}}, status=finished)),
                ("ReplicaSet", "replicasets", item("side", spec={})), ("Ingress", "ingresses", item("side", spec={})),
                ("IngressRoute", "ingressroutes", item("side-route", spec={"routes": []})),
                ("Pod", "pods", item("debug", spec={"containers": []}, status={"phase": "Succeeded"}))):
            name = extra["metadata"]["name"]
            with self.subTest(kind=kind), patch.dict(self.objects, {plural: [*self.objects.get(plural, []), extra]}):
                with self.assertRaisesRegex(setup.Stop, name):
                    self.observe("candidate-staging", "verify")
                with self.assertRaisesRegex(setup.Stop, name):
                    runtime.require_closable(apps, healthy | {kind: healthy[kind] | {name: extra}})
        # The same name in another namespace manages nothing here, and neither does another Application.
        for other in (item("apps", status={"resources": [dict(value, namespace="other") for value in apps[0]["status"]["resources"]]}),
                      item("other", status=apps[0]["status"])):
            with self.assertRaisesRegex(setup.Stop, "CronJob trove-artifact-backup, .*Service keycloak"):
                runtime.require_closable([other, apps[1]], healthy)
        # The Job of a first use has no controller. Its certificate is stored when it has succeeded.
        publisher = {"template": {"spec": {"serviceAccountName": runtime.PUBLISHER}}}
        for status, removable in (({"succeeded": 1}, True), ({"active": 1}, False)):
            with self.assertRaises(setup.Stop) as raised:
                runtime.require_closable(apps, healthy | {"Job": healthy["Job"] | {"first": item("first", spec=publisher, status=status)}})
            self.assertIn("Job first", str(raised.exception))
            self.assertEqual("this Job may be removed" in str(raised.exception), removable)
        # A controller of a kind that is not examined, another database cluster, and a database Service that is not internal.
        exposed = owned("trove-db-rw", "Cluster", "trove-db") | {"spec": {"type": "LoadBalancer"}}
        for kind, extra in (("Pod", owned("solver", "Challenge", "site")), ("Pod", owned("side-1", "Cluster", "trove-db-side")),
                            ("Service", exposed)):
            name = extra["metadata"]["name"]
            with self.subTest(name), self.assertRaisesRegex(setup.Stop, f"{kind} {name}"):
                runtime.require_closable(apps, healthy | {kind: healthy[kind] | {name: extra}})

    def test_an_internal_site_waits_for_the_first_publication_of_the_candidate(self):
        self.internal_runtime()
        job, pod = self.scheduled_publication(succeeded=1)
        image = pod["spec"]["containers"][0]["image"]
        pod["spec"]["containers"][0]["image"] = "ghcr.io/schmiedmayerlab/trove-server@sha256:" + "e" * 64
        clock, output, refusal = self.wait("cluster", lambda: pod["spec"]["containers"][0].update(image=image))
        self.assertEqual((refusal, len(clock.waits)), (None, 1))
        self.assertIn("has not run with the candidate", output)

    def test_legacy_disarm_transition_binds_setup_and_observer_to_consumed_receipt(self):
        self.e.certificate.pop("first_use_job")
        self.e.certificate.update(source="retained", current_version=fixtures.CERT_VERSION,
                                  leaf_sha256=fixtures.CERT_FINGERPRINT, legacy_cluster_uid=fixtures.CLUSTER_UID,
                                  legacy_serving_secret_uid=fixtures.SERVING_UID)
        self.fake.certificate_version = fixtures.CERT_VERSION
        self.staged()
        legacy = item("trove-main-tls-cert", apiVersion="cert-manager.io/v1", kind="Certificate",
                      spec={"secretName": runtime.SERVING, "dnsNames": [fixtures.HOST]})
        legacy["metadata"]["uid"] = ISSUED_UID
        self.objects["certificates"] = [legacy]
        receipt = self.operator.legacy_receipt_path()
        helper_calls = []
        pair_matches = True

        def invoke(*args, **kwargs):
            if args[0] == "git":
                return b"tracked"
            if args[:2] == (sys.executable, str(setup.RUNTIME_CHECK)):
                observer = setup.Setup(self.e, self.commands)
                return setup.encode(runtime.observe(observer, args[args.index("--stage") + 1],
                                    args[args.index("--phase") + 1], self.config))
            if args[:3] == (sys.executable, "-B", str(setup.TOOLS / "verify_aws_certificate.py")):
                if "--legacy-migration" in args:
                    helper_calls.append("legacy")
                    self.assertEqual(args[args.index("--cluster-uid") + 1], fixtures.CLUSTER_UID)
                    self.assertTrue(self.objects["certificates"] and pair_matches)
                scope = "Stored certificate" if "--stored-only" in args else "Matching stored and serving certificates"
                return f"{scope}, version {fixtures.CERT_VERSION}, leaf SHA-256 {fixtures.CERT_FINGERPRINT}".encode()
            if args[:3] == (sys.executable, "-B", str(setup.TOOLS / "bootstrap_aws_certificate.py")):
                helper_calls.append("bootstrap")
                self.assertFalse(self.objects["certificates"])
                self.assertEqual(args[args.index("--version") + 1], fixtures.CERT_VERSION)
                self.assertEqual(args[args.index("--fingerprint") + 1], fixtures.CERT_FINGERPRINT)
                if not pair_matches:
                    raise setup.Stop("Bootstrap pair differs.")
            if args[0] == "kubectl" and args[4] == "certificate":
                return setup.encode(legacy) if self.objects["certificates"] else b""
            return self.run_read(*args, **kwargs)

        is_file = Path.is_file
        with patch.object(self.commands, "run", side_effect=invoke), \
                patch.object(setup.Setup, "checked_tool", side_effect=lambda name: setup.TOOLS / name), \
                patch.object(Path, "is_file", lambda path: path in self.files or is_file(path)):
            before = self.operator.runtime_check("cluster-closed", self.config)
            proof = before["legacy_migration"]
            self.assertEqual(proof, self.operator.verify_legacy_before_disarm(self.config, before["certificate"]))
            self.assertEqual(proof["certificate"]["uid"], ISSUED_UID)
            self.assertNotIn(receipt, self.files)
            competing = item("competing", spec={"secretName": runtime.SERVING})
            with patch.dict(self.objects, {"certificates": [legacy, competing]}):
                with self.assertRaisesRegex(setup.Stop, "competing Certificate"):
                    self.observe("cluster-closed")
            changed = deepcopy(legacy)
            changed["metadata"]["uid"] = JOB_UID
            with patch.dict(self.objects, {"certificates": [changed]}):
                with self.assertRaisesRegex(setup.Stop, "exact verified pre-disarm identity"):
                    self.observe("cluster-closed")
            with self.assertRaises(setup.Stop):
                self.observe("cluster-closed", "verify")
            with self.assertRaises(setup.Stop):
                self.observe("candidate-staging")
            # The exact pre-disarm evidence is part of both approved observations.
            record_id = "a" * 32
            metadata = dict(self.e.binding(), stage="cluster-closed", record_id=record_id,
                            record_path="/runtime-fixture/plan", prerequisites=before, runtime_evidence=before)
            raw = setup.encode(metadata)
            approval = setup.sha(raw)
            issued = receipt.parent / f"issued-{record_id}"
            used = receipt.parent / f"used-{record_id}"
            self.files[issued] = setup.encode({"approval": approval, "path": metadata["record_path"]})
            self.files[used] = setup.encode({"approval": approval})
            self.objects["certificates"] = []
            for stage, phase in (("cluster-closed", "prepare"), ("cluster-closed", "verify"), ("certificate-registration", "prepare")):
                with self.subTest(stage=stage, phase=phase), self.assertRaisesRegex(setup.Stop, "Missing verified legacy disarm receipt"):
                    self.observe(stage, phase)
            self.files[receipt] = raw
            self.plan_changes.update({runtime.SERVING: {"uid": fixtures.SERVING_UID, "resource_version": "31"},
                                      "intent_pending": f"legacy:{fixtures.SERVING_UID}:" + "b" * 64})
            self.assertEqual(self.operator.runtime_check("cluster-closed", self.config, phase="verify")["legacy_migration"],
                             {"receipt_sha256": approval})
            after = self.operator.runtime_check("certificate-registration", self.config)
            self.assertEqual(after["legacy_migration"], {"receipt_sha256": approval})
            self.assertIn("legacy", helper_calls)
            self.assertIn("bootstrap", helper_calls)
            with patch.dict(self.files, {receipt: raw.replace(ISSUED_UID.encode(), JOB_UID.encode())}):
                with self.assertRaisesRegex(setup.Stop, "consumed approval"):
                    self.operator.runtime_check("certificate-registration", self.config)
            with patch.dict(self.files, {used: setup.encode({"approval": "b" * 64})}):
                with self.assertRaisesRegex(setup.Stop, "consumed approval"):
                    self.observe("certificate-registration")
            with patch.dict(self.e.certificate, {"leaf_sha256": "a" * 64}):
                with self.assertRaisesRegex(setup.Stop, "verified environment or retained pair"):
                    self.observe("certificate-registration")
            with self.assertRaisesRegex(setup.Stop, "approved bootstrap"):
                self.operator.certificate_bootstrap("certificate-registration", self.config, "c" * 64,
                                                    legacy_receipt={"receipt_sha256": "b" * 64})
            pair_matches = False
            with self.assertRaisesRegex(setup.Stop, "Bootstrap pair differs"):
                self.observe("certificate-registration")

    def test_actual_candidate_and_publication_gate(self):
        self.staged()
        self.assertEqual(self.observe("candidate-staging", "verify")["evidence"]["consumer_gate"], "closed")
        for obj, key, value in ((self.fake.root["spec"]["source"], "targetRevision", "a"*40),
                                (self.objects["applications"][2]["status"]["sync"], "revision", "b"*40),
                                (self.objects["cronjobs"][0]["spec"], "suspend", False),
                                (self.publisher["containers"][0], "image", "wrong")):
            with patch.dict(obj, {key: value}), self.assertRaises(setup.Stop):
                self.observe("candidate-staging", "verify")
        self.register()
        self.observe("certificate-registration", "verify")
        self.observe("certificate-issuance")
        self.fake.certificate_tags["ServingSecretUID"] = fixtures.CLUSTER_UID
        with self.assertRaisesRegex(setup.Stop, "registration"):
            self.observe("certificate-issuance")

    def retained(self, issuing=False):
        self.staged(issuing=issuing)
        self.register()
        self.e.certificate.pop("first_use_job")
        self.e.certificate.update(source="retained", current_version=fixtures.CERT_VERSION,
                                  leaf_sha256=fixtures.CERT_FINGERPRINT)
        self.fake.certificate_version = fixtures.CERT_VERSION
        tags = self.fake.certificate_tags
        tags.update(ServingBootstrap="ready", BootstrapIntent=tags["BootstrapIntent"].removesuffix("empty") + "ready")

    def test_retained_registration_and_issuance_preflight_use_verified_seed(self):
        self.retained()
        with patch.object(self.operator, "verify_certificate", side_effect=AssertionError("no Certificate yet")), \
             patch.object(self.operator, "certificate_bootstrap", wraps=self.operator.certificate_bootstrap) as plan:
            for stage, phase in (("certificate-registration", "prepare"), ("certificate-registration", "verify"),
                                 ("certificate-issuance", "prepare")):
                self.observe(stage, phase)
                plan.assert_called_with("certificate-registration", self.config)
                plan.reset_mock()
                for change in ({"fingerprint": "1"*64}, {"registration": {}},
                               {"publisher_role_id": None}, {"publisher_role_arn": fixtures.ROLE_ARN + "-old"},
                               {runtime.SERVING: {"uid": ISSUED_UID, "resource_version": "31"}}):
                    with patch.dict(self.plan_changes, change), self.assertRaises(setup.Stop):
                        self.observe(stage, phase)

    def test_issuance_is_private(self):
        self.staged(issuing=True)
        self.register()
        certificate = item("trove-main-tls-cert", spec={"secretName": runtime.ISSUED, "commonName": fixtures.HOST,
            "dnsNames": [fixtures.HOST], "issuerRef": {"group": "cert-manager.io", "kind": "ClusterIssuer",
                                                      "name": "letsencrypt-prod"}})
        self.objects["certificates"] = [certificate]
        self.observe("certificate-issuance", "verify")
        certificate["spec"]["secretName"] = runtime.SERVING
        with self.assertRaisesRegex(setup.Stop, "private issuance"):
            self.observe("certificate-issuance", "verify")

    def test_retained_issuance_requires_the_ordinary_pair_verifier_after_registration(self):
        self.retained(issuing=True)
        self.objects["certificates"] = [item("trove-main-tls-cert", spec={"secretName": runtime.ISSUED,
            "commonName": fixtures.HOST, "dnsNames": [fixtures.HOST],
            "issuerRef": {"group": "cert-manager.io", "kind": "ClusterIssuer", "name": "letsencrypt-prod"}})]
        with patch.object(self.operator, "verify_certificate", side_effect=setup.Stop("pair mismatch")) as verify:
            with self.assertRaisesRegex(setup.Stop, "pair mismatch"):
                self.observe("certificate-issuance", "verify")
            verify.assert_called_once_with(self.config)

    def test_issuance_projections_reject_replaced_or_misregistered_targets(self):
        self.register()
        store = self.operator.certificate_state()
        runtime.issuance_metadata(self.operator, self.config, store)
        for before, after in ((ISSUED_UID, fixtures.SERVING_UID), (fixtures.SERVING_UID, JOB_UID),
                              (self.e.certificate["generation"], "wrong"), ("kubernetes.io/tls", "Opaque")):
            def changed(*args):
                return self.run_read(*args).replace(before.encode(), after.encode())

            with patch.object(self.commands, "run", side_effect=changed), self.assertRaises(setup.Stop):
                runtime.issuance_metadata(self.operator, self.config, store)

    def first_use(self):
        self.staged(issuing=True)
        self.register()
        cert = item("trove-main-tls-cert", spec={"secretName": runtime.ISSUED, "commonName": fixtures.HOST,
            "dnsNames": [fixtures.HOST], "issuerRef": {"group": "cert-manager.io", "kind": "ClusterIssuer",
                                                      "name": "letsencrypt-prod"}},
            status={"conditions": [{"type": "Ready", "status": "True", "observedGeneration": 1}]})
        cert["metadata"]["generation"] = 1
        self.objects["certificates"] = [cert]
        self.observe("certificate-first-use")
        with self.assertRaisesRegex(setup.Stop, "first-use Job"):
            self.observe("certificate-first-use", "verify", JOB_UID)
        spec = deepcopy(self.publisher)
        spec["containers"][0]["args"] = ["--first-use"]
        name = self.e.certificate["first_use_job"]
        job = item(name, spec={"template": {"spec": spec}, "backoffLimit": 0, "activeDeadlineSeconds": 720})
        job["metadata"]["uid"] = JOB_UID
        self.objects["jobs"] = [job]
        return job

    def test_the_publisher_and_the_first_use_job_have_the_reviewed_deadline(self):
        job = self.first_use()
        self.observe("certificate-first-use", "verify", JOB_UID)
        for spec, reason in ((self.objects["cronjobs"][0]["spec"]["jobTemplate"]["spec"], "deadline of the publisher"),
                             (job["spec"], "deadline of the first-use Job")):
            for deadline in (None, 300, 721):
                with self.subTest(reason=reason, deadline=deadline), patch.dict(spec, activeDeadlineSeconds=deadline), \
                        self.assertRaisesRegex(setup.Stop, reason):
                    self.observe("certificate-first-use", "verify", JOB_UID)
        # A Pod deadline in the template or in the first-use Job ends the publisher before the Job's.
        for pod in (self.objects["cronjobs"][0]["spec"]["jobTemplate"]["spec"]["template"]["spec"], job["spec"]["template"]["spec"]):
            with self.subTest(pod=pod is self.publisher), patch.dict(pod, activeDeadlineSeconds=300), \
                    self.assertRaisesRegex(setup.Stop, "deadline of its own"):
                self.observe("certificate-first-use", "verify", JOB_UID)

    def test_submission_receipt_is_required_and_replacement_is_rejected(self):
        job = self.first_use()
        self.observe("certificate-first-use", "verify", JOB_UID)
        for uid in (None, "", "invalid", fixtures.CLUSTER_UID):
            with self.subTest(uid=uid), self.assertRaises(setup.Stop):
                self.observe("certificate-first-use", "verify", uid)
        with patch.dict(self.e.certificate, {"first_use_job_uid": JOB_UID}), self.assertRaises(setup.Stop):
            self.observe("certificate-first-use", "verify")
        with patch.dict(job["metadata"], {"uid": fixtures.CLUSTER_UID}), self.assertRaisesRegex(setup.Stop, "first-use Job"):
            self.observe("certificate-first-use", "verify", JOB_UID)
        with self.assertRaisesRegex(setup.Stop, "Only first-use"):
            self.observe("certificate-first-use", uid=JOB_UID)
        with self.assertRaisesRegex(setup.Stop, "Job remains"):
            self.observe("certificate-first-use")
        with patch.dict(job["spec"], {"parallelism": 2}), self.assertRaisesRegex(setup.Stop, "multiple"):
            self.observe("certificate-first-use", "verify", JOB_UID)

    def test_submission_cli_requires_one_uid(self):
        self.first_use()
        args = ["--descriptor", "site.json", "--stage", "certificate-first-use", "--phase", "verify",
                "--kubeconfig", str(self.config)]
        flag = ["--first-use-job-uid", JOB_UID]
        with patch.object(setup, "Environment", return_value=self.e), patch.object(runtime, "Observations", return_value=self.commands), \
             redirect_stdout(io.StringIO()) as out, redirect_stderr(io.StringIO()):
            self.assertEqual(runtime.main(args), 1)
            self.assertEqual(runtime.main(args + flag + flag), 1)
            self.assertEqual(runtime.main(args + flag), 0)
            self.assertEqual(setup.read_object(out.getvalue()), self.observe("certificate-first-use", "verify", JOB_UID))

    def test_setup_passes_the_submission_receipt_to_the_observer(self):
        self.first_use()

        def invoke(*args, **kwargs):
            if args[0] == "git":
                return b"tracked"
            if args[:2] == (sys.executable, str(setup.RUNTIME_CHECK)):
                with patch.object(setup, "Environment", return_value=self.e), \
                     patch.object(runtime, "Observations", return_value=self.commands), redirect_stdout(io.StringIO()) as out:
                    self.assertEqual(runtime.main(args[2:]), 0)
                    return out.getvalue().encode()
            return self.run_read(*args, **kwargs)

        with patch.object(self.commands, "run", side_effect=invoke):
            evidence = self.operator.runtime_check("certificate-first-use", self.config, phase="verify", first_use_job_uid=JOB_UID)
        self.assertEqual(evidence, self.observe("certificate-first-use", "verify", JOB_UID)["evidence"])

    def live_publisher(self, job):
        spec = deepcopy(job["spec"]["template"]["spec"])
        spec["containers"][0]["env"].extend([
            {"name": "AWS_ROLE_ARN", "value": fixtures.ROLE_ARN},
            {"name": "AWS_WEB_IDENTITY_TOKEN_FILE", "value": "/var/run/secrets/eks.amazonaws.com/serviceaccount/token"}])
        pod = item("publisher", spec=spec)
        pod["metadata"].update(uid=POD_UID, ownerReferences=[{"controller": True, "uid": JOB_UID, "kind": "Job",
                                                              "name": job["metadata"]["name"]}])
        self.objects["pods"] = [pod]
        return pod

    def test_publisher_irsa_requires_unique_exact_injected_values(self):
        pod = self.live_publisher(self.first_use())
        container = pod["spec"]["containers"][0]
        self.observe("certificate-first-use", "verify", JOB_UID)
        env = container["env"]
        env.extend([{"name": "AWS_DEFAULT_REGION", "value": fixtures.REGION},
                    {"name": "AWS_STS_REGIONAL_ENDPOINTS", "value": "regional"}])
        self.observe("certificate-first-use", "verify", JOB_UID)
        for entry in env:
            if not entry["name"].startswith("AWS_"):
                continue
            invalid = [env + [entry], env + [dict(entry, value="wrong")],
                       [dict(v, value="wrong") if v == entry else v for v in env]]
            if entry["name"] not in ("AWS_DEFAULT_REGION", "AWS_STS_REGIONAL_ENDPOINTS"):
                invalid.append([v for v in env if v != entry])
            for values in invalid:
                with self.subTest(key=entry["name"]), patch.dict(container, {"env": values}), self.assertRaises(setup.Stop):
                    self.observe("certificate-first-use", "verify", JOB_UID)

    def test_observer_rejects_stale_state_policy_and_previous_fixed_publisher_role(self):
        pod = self.live_publisher(self.first_use())
        self.objects["pods"] = [pod]
        for key, stale in (("role_id", "AROA" + "2" * 17), ("generation", "old"), ("role_arn", None)):
            with self.subTest(key=key), patch.dict(self.fake.values, {"certificate_publisher_" + key: stale}):
                with self.assertRaisesRegex(setup.Stop, "publisher"):
                    self.observe("certificate-first-use", "verify", JOB_UID)
        for stale in ({"uid": None}, {"resourceVersion": ""}, {"annotations": {"eks.amazonaws.com/role-arn": "old"}}):
            with patch.dict(self.service_account["metadata"], stale), self.assertRaisesRegex(setup.Stop, "ServiceAccount"):
                self.observe("certificate-first-use", "verify", JOB_UID)
        with patch.object(setup.publisher, "verify_retained_policy", side_effect=ValueError):
            with self.assertRaisesRegex(setup.Stop, "active certificate store policy"):
                self.observe("certificate-first-use", "verify", JOB_UID)
        env = pod["spec"]["containers"][0]["env"]
        role = next(entry for entry in env if entry["name"] == "AWS_ROLE_ARN")
        role["value"] = f"arn:aws:iam::{fixtures.ACCOUNT}:role/trove-dev-certificate-publisher"
        with self.assertRaisesRegex(setup.Stop, "authorized template"):
            self.observe("certificate-first-use", "verify", JOB_UID)

    def test_completed_scheduled_publisher_also_requires_exact_irsa(self):
        self.retained(issuing=True)
        spec = deepcopy(self.publisher)
        pod = self.live_publisher({"spec": {"template": {"spec": spec}}, "metadata": {"name": "scheduled"}})
        pod["status"] = {"phase": "Succeeded"}
        cron = self.objects["cronjobs"][0]
        cron["spec"]["suspend"] = False
        args = (self.e, "deployment", "prepare", True, True, True, {runtime.PUBLISHER: cron}, {}, {"scheduled": pod})
        runtime.publication(*args, role_arn=fixtures.ROLE_ARN)
        pod["spec"]["containers"][0]["env"][-1]["value"] = "/wrong/token"
        with self.assertRaisesRegex(setup.Stop, "authorized template"):
            runtime.publication(*args, role_arn=fixtures.ROLE_ARN)

    def test_publication_job_and_published_platform(self):
        job = self.first_use()
        self.node()
        manifest, config = self.oci.ids["server", "amd64"]
        platform = self.oci.candidate["images"]["server"]["platforms"]["amd64"]
        record = dict(setup.read_object(self.oci.blobs[platform]), digest=platform)
        path = self.directory / "platform"
        self.files[path] = setup.encode(record)
        self.e.evidence_files["server_platform_record"] = (path, setup.sha(self.files[path]))
        self.fake.certificate_version = fixtures.CERT_VERSION
        self.e.certificate.update(current_version=fixtures.CERT_VERSION, leaf_sha256=fixtures.CERT_FINGERPRINT,
                                  first_use_job_uid=job["metadata"]["uid"])
        job["status"] = {"succeeded": 1, "conditions": [{"type": "Complete", "status": "True"}]}
        result = {"name": "publish-certificate", "restartCount": 0, "state": {"terminated": {"exitCode": 0}},
                  "imageID": runtime.image(self.e)}
        pod = self.live_publisher(job)
        pod["spec"]["nodeName"] = "one"
        pod["status"] = {"phase": "Succeeded", "containerStatuses": [result]}
        with patch.object(self.operator, "verify_certificate") as verify, \
             patch.object(self.operator, "certificate_bootstrap", wraps=self.operator.certificate_bootstrap) as plan:
            self.observe("certificate-ready")
            verify.assert_not_called()
            plan.assert_called_once_with("certificate-ready", self.config)
            self.assertEqual(self.requests.call_count, 8)
            with patch.dict(result, imageID=manifest):
                self.observe("certificate-ready")
            with patch.dict(result, imageID=config):
                with self.assertRaisesRegex(setup.Stop, "independent manifest"):
                    self.observe("certificate-ready")
                archive = self.directory / "manifest"
                self.files[archive] = self.oci.blobs[manifest]
                with patch.dict(self.e.evidence_files, server_runtime_manifest=(archive, manifest[7:])):
                    self.observe("certificate-ready")
            other = setup.encode(dict(record, manifests=[]))
            with patch.dict(self.files, {path: other}), \
                 patch.dict(self.e.evidence_files, server_platform_record=(path, setup.sha(other))), \
                 self.assertRaisesRegex(setup.Stop, "independent publication"):
                self.observe("certificate-ready")
            for change in ({"job_uid": POD_UID}, {"pod_uid": JOB_UID}, {"node_uid": POD_UID},
                           {"node_platform": "linux/arm64"}, {"pod_resource_version": "8"}):
                with patch.dict(self.plan_changes, {"publication": change}), \
                     self.assertRaisesRegex(setup.Stop, "publication proof"):
                    self.observe("certificate-ready")
            pending = "ready:" + "7"*64
            with patch.dict(self.fake.certificate_tags, {"BootstrapIntent": pending}), \
                 patch.object(self.operator, "resume_intent", pending):
                self.observe("certificate-ready")
                verify.assert_not_called()
            with patch.dict(result, {"imageID": fixtures.DIGEST}), self.assertRaisesRegex(setup.Stop, "runtime image"):
                self.observe("certificate-ready")
            with patch.dict(self.e.certificate, {"first_use_job_uid": fixtures.CLUSTER_UID}), self.assertRaises(setup.Stop):
                self.observe("certificate-ready")
            with self.assertRaisesRegex(setup.Stop, "readiness verification"):
                self.observe("certificate-ready", "verify")
            self.fake.certificate_tags.update(ServingBootstrap="ready",
                BootstrapIntent=self.fake.certificate_tags["BootstrapIntent"].removesuffix("empty") + "ready")
            self.observe("certificate-ready", "verify")
            verify.assert_called_once_with(self.config)

    def test_resume_is_bound_to_exact_stage_and_intent(self):
        self.staged()
        intent = "empty:" + "a"*64
        self.fake.certificate_tags["BootstrapIntent"] = intent
        self.operator.resume_intent = intent
        with patch.object(self.operator, "certificate_bootstrap", wraps=self.operator.certificate_bootstrap) as plan:
            self.observe("certificate-registration")
            plan.assert_called_once_with("certificate-registration", self.config)
            with self.assertRaisesRegex(setup.Stop, "Resume"):
                self.observe("candidate-staging")
            self.operator.resume_intent = "empty:" + "b"*64
            with self.assertRaisesRegex(setup.Stop, "intent differs"):
                self.observe("certificate-registration")

    def authorize(self, mode, /, **changes):
        """The record of recover_aws_environment.py verify for the live databases."""
        restored = mode == "retained-restored"
        self.authority = {"schema_version": 1, **{key: self.e.data[key] for key in runtime.SITE}, "mode": mode,
                          "archive_generation": self.e.data["site"]["archive_generation"],
                          "reconciled": {"erased_jobs": 0, "settled_reservations": 1} if restored else None,
                          "databases": {cluster["metadata"]["name"]: {
                              "uid": cluster["metadata"]["uid"], "system_identifier": cluster["status"]["systemID"],
                              "recovered_from": "trove-db-source" if restored else None,
                              "recovered_to": {"timeline": 1, "lsn": "0/6000000", "last_transaction": None,
                                               "archive_end": "verified", "later_files": None}
                              if restored else None}
                              for cluster in self.objects["clusters"]}} | changes
        self.e.activation_record["data_authority"]["mode"] = mode
        path = self.directory / "data-authority"
        self.files[path] = setup.encode(self.authority)
        self.e.evidence_files["data_authority_proof"] = (path, setup.sha(self.files[path]))

    def ready_runtime(self):
        self.retained(issuing=True)
        self.barman_fixture()
        self.node()
        self.resources[-2]["instances"][0]["attributes"]["input"]["ready"] = True
        self.site = {"archive_generation": self.e.data["site"]["archive_generation"], "public_access": "true"}
        self.resources.append(resource("terraform_data", "site_values", {"input": self.site, "output": self.site}))
        self.objects["cronjobs"][0]["spec"]["suspend"] = False
        root, apps, infrastructure, traefik = self.objects["applications"]
        for app in (root, apps, infrastructure):
            app["status"]["health"] = {"status": "Healthy"}
        apps["spec"]["source"]["path"] = "TroveInfrastructure/apps/" + self.e.data["site"]["overlay"]
        infrastructure["spec"]["source"]["kustomize"]["components"].remove("../components/consumers-closed")
        for setting in traefik["spec"]["sources"][0]["helm"]["valuesObject"].values():
            setting["enabled"] = True
        cert = item("trove-main-tls-cert", spec={"secretName": runtime.ISSUED, "commonName": fixtures.HOST,
            "dnsNames": [fixtures.HOST], "issuerRef": {"group": "cert-manager.io", "kind": "ClusterIssuer",
                                                       "name": "letsencrypt-prod"}},
            status={"conditions": [{"type": "Ready", "status": "True", "observedGeneration": 1}]})
        cert["metadata"]["generation"] = 1
        self.objects["certificates"] = [cert]
        self.operator.verify_certificate = Mock()
        self.e.activation_record = {"data_authority": {"mode": "fresh-empty"},
                                    "certificate": {"cluster_uid": fixtures.CLUSTER_UID,
                                                    "serving_secret_uid": fixtures.SERVING_UID,
                                                    "version": fixtures.CERT_VERSION}}
        self.e.evidence_files["activation"] = self.e.evidence_files["custody_proof"]
        self.authorize("fresh-empty")
        host = f"Host(`{fixtures.HOST}`)"
        routes = {"http-redirect": item("http-redirect")}
        for name, matches in (("auth-ingress", [host + " && PathPrefix(`/auth`)"]),
                              ("trove-ingress", [host, host + " && PathPrefix(`/api`) && !PathPrefix(`/api/v0/health/ready`)"])):
            routes[name] = item(name, spec={"routes": [{"match": value} for value in matches],
                                           "tls": {"secretName": runtime.SERVING}})
        services = {"traefik": item("traefik", spec={"type": "LoadBalancer"},
                                   status={"loadBalancer": {"ingress": [{"hostname": "fixture"}]}})}
        self.objects.update(ingressroutes=list(routes.values()),
                            services=list(services.values()), deployments=[], pods=[], replicasets=[])
        for index, name in enumerate((*runtime.runtime_images.TARGETS, "keycloak", "traefik")):
            pod = item(name, spec={"containers": []}, status={"phase": "Running"})
            if name in self.oci.pods:
                pod.update({key: self.oci.pods[name][0][key] for key in ("spec", "status")})
            pod["status"]["conditions"] = [{"type": "Ready", "status": "True"}]
            pod["metadata"].update(labels={"app": name}, uid=f"12345678-1234-1234-1234-{index:012d}")
            template = deepcopy(pod["spec"])
            template.pop("nodeName", None)
            deployment = item(name, spec={"selector": {"matchLabels": {"app": name}}, "replicas": 1,
                                         "template": {"spec": template}},
                              status={"observedGeneration": 1, "updatedReplicas": 1, "availableReplicas": 1,
                                      "readyReplicas": 1, "replicas": 1})
            deployment["metadata"].update(generation=1, uid=f"32345678-1234-1234-1234-{index:012d}",
                                          annotations={"deployment.kubernetes.io/revision": "2"})
            if name == "trove-server":
                annotations = {"troveplatform.org/fhir-validator-identity": self.e.validator}
                deployment["spec"]["template"]["metadata"] = {"annotations": annotations.copy()}
                pod["metadata"]["annotations"] = annotations.copy()
            rs = deepcopy(deployment)
            rs["metadata"].update(name=name+"-rs", uid=f"22345678-1234-1234-1234-{index:012d}",
                                  ownerReferences=[{"controller": True, "kind": "Deployment", "name": name,
                                                    "uid": deployment["metadata"]["uid"]}])
            pod["metadata"]["ownerReferences"] = [{"controller": True, "kind": "ReplicaSet", "name": name+"-rs",
                                                   "uid": rs["metadata"]["uid"]}]
            self.objects["deployments"].append(deployment)
            self.objects["replicasets"].append(rs)
            self.objects["pods"].append(pod)

    def test_ready_gate_needs_live_pods_matching_every_candidate_image(self):
        self.ready_runtime()

        self.assertEqual(self.observe("deployment")["evidence"]["consumer_gate"], "ready")
        self.operator.verify_certificate.assert_called_with(self.config)
        self.assertEqual(self.requests.call_count, 32)
        for pod in self.objects["pods"][:3]:
            status = pod["status"]
            for container in status["containerStatuses"] + status.get("initContainerStatuses", []):
                with patch.dict(container, imageID=fixtures.DIGEST), self.assertRaisesRegex(setup.Stop, "runtime image"):
                    self.observe("deployment")
        server = self.objects["pods"][0]
        with patch.dict(server["spec"]["containers"][1], image="stale"), self.assertRaisesRegex(setup.Stop, "staged images"):
            self.observe("deployment")
        with patch.dict(self.objects, pods=self.objects["pods"][1:]), self.assertRaisesRegex(setup.Stop, "lingering"):
            self.observe("deployment")
        rs = self.objects["replicasets"][0]
        for meta in (server["metadata"], rs["metadata"]):
            with patch.dict(meta["ownerReferences"][0], uid=JOB_UID), self.assertRaisesRegex(setup.Stop, "ReplicaSet"):
                self.observe("deployment")
        with patch.dict(rs["metadata"]["annotations"], {"deployment.kubernetes.io/revision": "1"}), \
             self.assertRaisesRegex(setup.Stop, "ReplicaSet"):
            self.observe("deployment")

    def test_a_cluster_change_follows_an_automatic_deployment(self):
        """The marker names the candidate of the last cluster stage, and the live root the recorded one."""
        self.ready_runtime()
        marker = next(item for item in self.resources if item["name"] == "certificate_activation")["instances"][0]["attributes"]["input"]
        running = marker["candidate"]
        marker["candidate"] = activated = {name: "sha256:" + "8" * 64 for name in running} | {"revision": "8" * 40}
        self.assertEqual(self.observe("cluster")["evidence"]["consumer_gate"], "ready")
        for stage, phase in (("cluster", "verify"), ("deployment", "prepare"), ("deployment", "verify"), ("github", "prepare")):
            with self.subTest(stage=stage, phase=phase), self.assertRaisesRegex(setup.Stop, "activation differs"):
                self.observe(stage, phase)
        # The placeholders that the candidate validation of aws-cluster refuses.
        zeros = [{"revision": "0" * 40}] + [{name: "sha256:" + "0" * 64} for name in running if name != "revision"]
        self.assertEqual(len(zeros), 6)
        for change in ({"revision": "main"}, {"server_digest": "8" * 64}, {"web_digest": None}, {"other": "value"}, *zeros):
            with self.subTest(change=change), patch.dict(activated, change), self.assertRaisesRegex(setup.Stop, "activation differs"):
                self.observe("cluster")
        for change in ({"candidate": None}, {"generation": "another"}, {"other": "value"}):
            with self.subTest(change=change), patch.dict(marker, change), self.assertRaisesRegex(setup.Stop, "activation differs"):
                self.observe("cluster")
        with patch.object(self.e, "activation_record", None), self.assertRaisesRegex(setup.Stop, "activation differs"):
            self.observe("cluster")
        source = self.fake.root["spec"]["source"]
        for name in source["kustomize"]["commonAnnotations"]:
            with self.subTest(name=name), patch.dict(source["kustomize"]["commonAnnotations"], {name: "sha256:" + "8" * 64}), \
                    self.assertRaisesRegex(setup.Stop, "immutable candidate"):
                self.observe("cluster")
        with patch.dict(source, targetRevision=activated["revision"]), self.assertRaisesRegex(setup.Stop, "immutable candidate"):
            self.observe("cluster")
        # After the apply the marker names the running candidate.
        marker["candidate"] = running
        for stage, phase in (("cluster", "verify"), ("deployment", "prepare"), ("github", "prepare")):
            self.observe(stage, phase)

    def test_the_first_publication_ends_with_the_first_recorded_deployment(self):
        """Its finished Job runs the earlier candidate, so the operator deletes it."""
        self.ready_runtime()
        job, pod = self.publisher_job(1)
        del job["metadata"]["ownerReferences"]
        with self.assertRaisesRegex(setup.Settling, "has not run with the candidate"):
            self.observe("cluster")
        self.objects["jobs"].remove(job)
        self.objects["pods"].remove(pod)
        self.observe("cluster")

    def test_disposable_recovery_selects_the_disposable_infrastructure(self):
        disposable = {"mode": "disposable", "window_days": None}
        self.ready_runtime()
        infrastructure, apps = (next(app for app in self.objects["applications"] if app["metadata"]["name"] == name)["spec"]["source"]
                                for name in ("infrastructure", "apps"))
        marker = next(item for item in self.resources if item["name"] == "certificate_activation")["instances"][0]["attributes"]["input"]
        root = Path(runtime.__file__).parents[2]

        def applications(stage, phase):
            live = {app["metadata"]["name"]: app for app in self.objects["applications"]}
            return runtime.applications(self.operator, self.config, {"resources": self.resources}, live, stage, phase)
        components = infrastructure["kustomize"]["components"]
        gateway = self.objects["applications"][-1]["spec"]["sources"][0]["helm"]["valuesObject"]
        for public in (True, False):
            if not public:
                marker["ready"], self.site["public_access"] = False, "false"
                components.append("../components/consumers-closed")
                for setting in gateway.values():
                    setting["enabled"] = False
            for overlay in ("aws", "aws-dev"):
                apps["path"] = "TroveInfrastructure/apps/" + (overlay if public else "closed")
                stage, gate = (("cluster", "verify"), "ready") if public else (("certificate-issuance", "verify"), "closed")
                for policy, expected, other in (({"mode": "bounded", "window_days": 14}, overlay, overlay + "-disposable"),
                                                (disposable, overlay + "-disposable", overlay)):
                    self.assertTrue((root / "TroveInfrastructure/infrastructure" / expected / "kustomization.yaml").is_file())
                    with self.subTest(public=public, expected=expected), patch.dict(self.e.data, recovery_policy=policy), \
                            patch.dict(self.e.data["site"], overlay=overlay):
                        infrastructure["path"] = "TroveInfrastructure/infrastructure/" + expected
                        self.assertEqual(applications(*stage)[2], gate)
                        infrastructure["path"] = "TroveInfrastructure/infrastructure/" + other
                        with self.assertRaisesRegex(setup.Stop, "Unexpected Application source"):
                            applications(*stage)

    def internal_runtime(self):
        """The consumers after a cluster stage without activation evidence."""
        self.ready_runtime()
        self.e.activation_record = None
        self.site["public_access"] = "false"
        _, _, infrastructure, traefik = self.objects["applications"]
        infrastructure["spec"]["source"]["kustomize"]["components"].append("../components/consumers-internal")
        for setting in traefik["spec"]["sources"][0]["helm"]["valuesObject"].values():
            setting["enabled"] = False
        self.objects["ingressroutes"], self.objects["services"] = [], [item("keycloak", spec={"type": "ClusterIP"})]
        self.objects["deployments"] = [deployment for deployment in self.objects["deployments"]
                                       if deployment["metadata"]["name"] != "traefik"]
        server = next(item for item in self.objects["deployments"] if item["metadata"]["name"] == "trove-server")
        server["spec"]["replicas"] = 0
        self.objects["cronjobs"].append(item("trove-artifact-cleanup", spec={"suspend": True}))
        return server

    def test_consumers_without_activation_evidence_stay_internal(self):
        server = self.internal_runtime()
        for phase in ("prepare", "verify"):
            evidence = self.observe("cluster", phase)["evidence"]
            self.assertEqual(evidence["consumer_gate"], "internal")
            self.assertNotIn("activation_evidence_sha256", evidence)
        cleanup, traefik = self.objects["cronjobs"][-1], self.objects["applications"][-1]
        for values, change, message in (
                (server["spec"], {"replicas": 1}, "server or the artifact cleanup"),
                (cleanup["spec"], {"suspend": False}, "server or the artifact cleanup"),
                (self.objects, {"services": [item("other", spec={"type": "LoadBalancer"})]}, "public route"),
                (self.objects, {"ingressroutes": [item("auth-ingress", spec={"routes": []})]}, "public route"),
                (traefik["spec"]["sources"][0]["helm"]["valuesObject"], {"service": {"enabled": True}}, "Gateway settings"),
                (self.site, {"public_access": "true"}, "gate")):
            with self.subTest(change=change), patch.dict(values, change), self.assertRaisesRegex(setup.Stop, message):
                self.observe("cluster")
        with self.assertRaisesRegex(setup.Stop, "activation is missing"):
            self.observe("deployment")

    def test_named_archive_generation_is_activated_and_served(self):
        generation = "12345678-1234-4234-8234-123456789abc"
        self.ready_runtime()
        self.retained_custody()
        _, _, clusters, _ = self.barman_fixture()
        for cluster in clusters:
            cluster["spec"]["plugins"] = live_plugins(generation, cluster["metadata"]["name"])
        self.objects["customresourcedefinitions"].extend(item(name, None) for name in
            ("clusters.postgresql.cnpg.io", "objectstores.barmancloud.cnpg.io"))
        self.e.data["site"]["archive_generation"] = self.fake.values["archive_generation"] = generation
        self.e.evidence_files["activation"] = self.e.evidence_files["custody_proof"]
        self.authorize("retained-restored")
        self.site["archive_generation"] = generation
        # The restore started these base backups under the generation.
        for value in self.objects["backups"]:
            value["metadata"]["labels"] = {"troveplatform.org/archive-generation": generation}
        evidence = self.observe("deployment", "verify")["evidence"]
        self.assertEqual(evidence["consumer_gate"], "ready")
        self.assertRegex(evidence["barman_sha256"], "^[a-f0-9]{64}$")
        self.assertEqual(evidence["activation_evidence_sha256"], self.e.evidence("activation")[1])
        with patch.dict(self.e.evidence_files), self.assertRaisesRegex(setup.Stop, "data_authority_proof evidence is pending"):
            del self.e.evidence_files["data_authority_proof"]
            self.observe("deployment", "verify")
        with patch.dict(self.fake.values, archive_generation="22345678-1234-4234-8234-123456789abc"), \
             self.assertRaisesRegex(setup.Stop, "archive generation"):
            self.observe("deployment", "verify")
        with patch.dict(clusters[1]["spec"], plugins=live_plugins(None, "keycloak-db")), \
             self.assertRaisesRegex(setup.Stop, "archive target"):
            self.observe("deployment", "verify")

    def test_validator_identity_must_match_each_controller_and_live_server_pod(self):
        self.ready_runtime()
        annotation = "troveplatform.org/fhir-validator-identity"
        metadata = [self.objects[kind][0]["spec"]["template"]["metadata"]
                    for kind in ("deployments", "replicasets")]
        metadata.append(self.objects["pods"][0]["metadata"])
        for meta in metadata:
            with patch.dict(meta["annotations"], {annotation: "stale"}), \
                 self.assertRaisesRegex(setup.Stop, "Live validator identity"):
                self.observe("deployment")

    def test_node_and_pod_must_be_current_across_evidence_reads(self):
        self.ready_runtime()
        node = self.objects["nodes"][0]
        for target, change in ((self.objects, {"nodes": []}), (node["metadata"], {"name": "other"}),
                (node["metadata"]["labels"], {"kubernetes.io/arch": "arm64"}),
                (node["status"]["nodeInfo"], {"operatingSystem": "windows"}),
                (node["status"]["conditions"][0], {"status": "False"})):
            with patch.dict(target, change), self.assertRaisesRegex(setup.Stop, "Node"):
                self.observe("deployment")
        self.requests.assert_not_called()
        for target in (node, self.objects["pods"][0]):
            with patch.dict(target["metadata"]):
                self.operator.verify_certificate.side_effect = lambda path=None: path and target["metadata"].update(uid=JOB_UID)
                with self.assertRaisesRegex(setup.Stop, "changed during runtime"):
                    self.observe("deployment")

    def test_registry_bytes_and_revision_labels(self):
        with patch.dict(self.e.data, candidate_sha256="0"*64), self.assertRaises(ValueError):
            runtime.collect_images(self.e, server_only=False)
        self.requests.assert_not_called()
        blobs = runtime.collect_images(self.e, server_only=False)
        self.assertEqual(blobs, self.oci.blobs)
        index = self.e.digests["server"]
        for bad in (blobs[index] + b" ", b"x" * (runtime.deploy_function.MAX_DOCUMENT + 1)):
            with patch.dict(self.oci.blobs, {index: bad}), self.assertRaises((ValueError, runtime.deploy_function.Refused)):
                runtime.collect_images(self.e, server_only=True)
        self.oci.build(mutate_config=lambda config: config["config"]["Labels"].update(
            {runtime.deploy_function.REVISION_LABEL: "f"*40 if config["architecture"] == "arm64" else fixtures.REVISION}))
        candidate = dict(fixtures.candidate(), images=self.oci.candidate["images"])
        self.e.candidate_bytes = setup.encode(candidate)
        self.e.data["candidate_sha256"] = setup.sha(self.e.candidate_bytes)
        self.e.digests = setup.set_aws_revision.candidate_values(candidate)[1]
        with self.assertRaisesRegex(setup.Stop, "revision label"):
            runtime.collect_images(self.e, server_only=False)

    def test_ready_marker_cannot_substitute_for_live_consumers(self):
        self.staged(issuing=True)
        marker = self.resources[-2]["instances"][0]["attributes"]["input"]
        marker["ready"] = True
        with self.assertRaisesRegex(setup.Stop, "consumer gate"):
            self.observe("certificate-issuance", "verify")
        with self.assertRaisesRegex(setup.Stop, "Gateway"):
            runtime.consumers(self.e, lambda *args: {}, {}, {}, {}, {}, "ready")

    def activation_refuses(self, message):
        with self.assertRaisesRegex(setup.Stop, message):
            runtime.activation(self.operator, self.config, True)

    def test_only_a_data_authority_record_can_activate(self):
        self.barman_fixture()
        for mode in ("fresh-empty", "retained-restored"):
            self.e.activation_record = {"data_authority": {"mode": mode}}
            self.e.evidence_files["data_authority_proof"] = self.e.evidence_files["custody_proof"]
            self.activation_refuses("missing or unknown fields")
            self.authorize(mode)
            runtime.activation(self.operator, self.config, True)
            complete = self.authority
            for change, message in (
                    ({"unknown": 1}, "unknown fields"), ({"schema_version": True}, "another site"), ({"hostname": "other"}, "another site"),
                    ({"mode": "retained-restored" if mode == "fresh-empty" else "fresh-empty"}, "another site or mode"),
                    ({"archive_generation": JOB_UID}, "another archive generation"), ({"archive_generation": None}, "another archive generation"),
                    ({"databases": {}}, "missing or unknown"), ({"reconciled": {"erased_jobs": 0}}, "missing or unknown|no reconcile"),
                    ({"reconciled": {"erased_jobs": True, "settled_reservations": 0}}, "invalid reconcile|no reconcile")):
                with self.subTest(mode=mode, change=change):
                    self.authorize(mode, **change)
                    if "mode" in change:
                        self.e.activation_record["data_authority"]["mode"] = mode
                    self.activation_refuses(message)
            for name, database in complete["databases"].items():
                position = {"timeline": 1, "lsn": "0/6000000", "last_transaction": None, "archive_end": "verified", "later_files": None}
                files = {"count": 1, "first": "a", "last": "a", "sha256": "0" * 64}
                for change in ({"unknown": 1}, {"recovered_to": None if mode == "retained-restored" else "now"},
                               {"recovered_to": "the end of the archive"}, {"recovered_to": position | {"archive_end": "unknown"}},
                               {"recovered_to": position | {"archive_end": "accepted"}},
                               {"recovered_to": position | {"archive_end": "accepted", "later_files": files | {"count": 0}}},
                               {"recovered_to": position | {"archive_end": "accepted", "later_files": files | {"sha256": "0"}}},
                               {"recovered_to": position | {"later_files": files}}, {"recovered_to": position | {"lsn": "6000000"}},
                               {"recovered_from": 1}, {"uid": JOB_UID[:-1] + "0"}, {"system_identifier": "9" * 19}):
                    with self.subTest(mode=mode, name=name, change=change):
                        self.authorize(mode, databases=complete["databases"] | {name: database | change})
                        self.activation_refuses("unknown fields|recovery point|is not the database")
                for missing in database:
                    self.authorize(mode, databases=complete["databases"] | {name: {
                        key: value for key, value in database.items() if key != missing}})
                    self.activation_refuses("missing or unknown")
            for missing in complete:
                self.authorize(mode)
                del self.authority[missing]
                path = self.e.evidence_files["data_authority_proof"][0]
                self.files[path] = setup.encode(self.authority)
                self.e.evidence_files["data_authority_proof"] = (path, setup.sha(self.files[path]))
                self.activation_refuses("missing or unknown")

    def test_a_database_recreated_after_the_record_does_not_activate(self):
        self.ready_runtime()
        self.observe("deployment")
        for cluster in self.objects["clusters"]:
            name = cluster["metadata"]["name"]
            # Argo CD recreates a lost Cluster empty; a lost volume alone leaves the Cluster and changes the system.
            for values, change in ((cluster["metadata"], {"uid": "99999999-1234-1234-1234-123456789012"}), (cluster["status"], {"systemID": "9" * 19})):
                with self.subTest(name=name), patch.dict(values, change), \
                     self.assertRaisesRegex(setup.Stop, f"live {name} is not the database"):
                    self.observe("deployment")
            with patch.dict(cluster["status"], systemID=None), self.assertRaisesRegex(setup.Stop, "no PostgreSQL system identifier"):
                self.observe("deployment")
        first, second = self.objects["clusters"]
        uids = first["metadata"]["uid"], second["metadata"]["uid"]
        with patch.dict(first["metadata"], uid=uids[1]), patch.dict(second["metadata"], uid=uids[0]), self.assertRaisesRegex(setup.Stop, "is not the database"):
            self.observe("deployment")

    def test_a_record_of_another_generation_does_not_activate(self):
        self.ready_runtime()
        self.authorize("fresh-empty", archive_generation="12345678-1234-4234-8234-123456789abc")
        with self.assertRaisesRegex(setup.Stop, "another archive generation"):
            self.observe("deployment")

    def test_disposable_recovery_needs_empty_databases_only_for_the_first_activation(self):
        self.barman_fixture()
        self.e.activation_record = {"data_authority": {}}
        with patch.dict(self.e.data, recovery_policy={"mode": "disposable", "window_days": None}), \
             patch.dict(self.e.data["site"], archive_generation=None):
            self.authorize("fresh-empty")
            runtime.activation(self.operator, self.config, False)
            with patch.dict(self.objects["clusters"][0]["metadata"], uid="99999999-1234-1234-1234-123456789012"):
                with self.assertRaisesRegex(setup.Stop, "is not the database"):
                    runtime.activation(self.operator, self.config, False)
                # A reset replaced the database of the running environment.
                runtime.activation(self.operator, self.config, True)
            self.authorize("retained-restored")
            with self.assertRaisesRegex(setup.Stop, "another archive generation"):
                runtime.activation(self.operator, self.config, False)

    @contextmanager
    def observer_process(self):
        """Run the real observer behind setup's command interface, with its exit code and its output."""
        def process(args, **_):
            with redirect_stdout(io.StringIO()) as out, redirect_stderr(io.StringIO()) as error:
                code = runtime.main(args[2:])
            return subprocess.CompletedProcess(args, code, out.getvalue().encode(), error.getvalue().encode())

        def run(*args, **kwargs):
            if args[0] == "git":
                return b"tracked"
            if args[-1] == "--raw=/readyz":
                return b"ok"
            if args[:2] == (sys.executable, str(setup.RUNTIME_CHECK)):
                with patch("subprocess.run", side_effect=process):
                    return setup.Commands.run(self.commands, *args)
            return self.run_read(*args, **kwargs)

        with patch.object(self.commands, "run", side_effect=run), patch.object(setup, "Environment", return_value=self.e), \
             patch.object(runtime, "Observations", return_value=self.commands), \
             patch.object(setup, "Setup", return_value=self.operator):
            yield

    def wait(self, stage, *changes, phase="verify"):
        """Run setup's runtime check with the real observer and return its clock, output and refusal."""
        clock = self.operator.clock = Clock(*changes)
        refusal = None
        with self.observer_process(), redirect_stdout(io.StringIO()) as out:
            try:
                self.operator.runtime_check(stage, self.config, phase=phase)
            except setup.Stop as error:
                refusal = str(error)
        return clock, out.getvalue(), refusal

    def test_an_apply_waits_until_the_candidate_has_reconciled(self):
        self.staged()
        root, _, infrastructure, _ = self.objects["applications"]
        final = deepcopy(infrastructure["status"]["sync"])
        root["operation"] = {"sync": {}}
        root["status"]["sync"]["comparedTo"] = {"source": {**root["spec"]["source"], "targetRevision": "b" * 40}}
        infrastructure["status"] = {}
        clock, output, refusal = self.wait(
            "candidate-staging",
            lambda: root.pop("operation"),
            lambda: root["status"]["sync"].pop("comparedTo"),
            lambda: infrastructure.update(status={"sync": {"status": "OutOfSync", "revision": "b" * 40}}),
            lambda: infrastructure.update(status={"sync": final}))
        self.assertIsNone(refusal)
        self.assertEqual(clock.waits, [setup.SETTLE_INTERVAL] * 4)
        self.assertEqual(output.count("Waiting for candidate-staging"), 4)
        self.assertIn("infrastructure", output)

    def scheduled_publication(self, **status):
        """A Job of the publisher's schedule and its Pod, as they appear while the consumers run."""
        job = item("trove-certificate-publisher-29968650", spec={"template": {"spec": deepcopy(self.publisher)}}, status=status)
        job["metadata"]["uid"] = JOB_UID
        running = self.objects["pods"]
        pod = self.live_publisher(job)
        pod["status"] = {"phase": "Succeeded" if status.get("succeeded") else "Failed" if status.get("failed") else "Running"}
        self.objects.update(jobs=[job], pods=[*running, pod])
        return job, pod

    def test_a_public_site_settles_after_its_rollout(self):
        self.ready_runtime()
        job, pod = self.scheduled_publication(active=1)
        application = self.objects["applications"][1]
        application["status"]["health"]["status"] = "Progressing"
        service, = self.objects["services"]
        address = service.pop("status")
        deployments = self.objects["deployments"]
        rollout = deployments[0].pop("status")
        replicaset = self.objects["replicasets"][0]
        ready = replicaset.pop("status")
        certificate, = self.objects["certificates"]
        issued = certificate.pop("status")
        node = self.objects["nodes"][0]["status"]["conditions"][0]
        node["status"] = "False"
        self.objects["deployments"] = []
        lost = [True]

        def finish():
            job["status"] = {"succeeded": 1}
            pod["status"]["phase"] = "Succeeded"

        def lose_connection(path):
            if lost:
                lost.pop()
                raise setup.Settling("kubectl --kubeconfig failed (exit 1).")

        self.operator.publisher_account = Mock(side_effect=lose_connection)
        clock, output, refusal = self.wait(
            "cluster",
            lambda: application["status"]["health"].update(status="Healthy"),
            lambda: None,
            finish,
            lambda: self.objects.update(deployments=deployments),
            lambda: service.update(status={"loadBalancer": {}}),
            lambda: service.update(status=address),
            lambda: deployments[0].update(status=rollout),
            lambda: replicaset.update(status=ready),
            lambda: node.update(status="True"),
            lambda: certificate.update(status=issued))
        self.assertIsNone(refusal, output)
        reasons = [line.partition(" s: ")[2] for line in output.splitlines()]
        for reason, expected in zip(reasons, (
                "The Application apps has not reconciled: Synced, Progressing, no operation.", "kubectl --kubeconfig failed",
                "A certificate publication is running.", "Gateway or consumers are missing.", "The load balancer of the gateway has no address.",
                "The load balancer of the gateway has no address.", "The rollout of trove-server is not complete.",
                "Expected one active ReplicaSet of trove-server|ReplicaSet or Pod ownership of trove-server", "Node one is not ready",
                "Private issuance is not ready."), strict=True):
            self.assertRegex(reason, expected)

    def test_an_internal_site_settles_when_keycloak_exists(self):
        self.internal_runtime()
        deployments = self.objects["deployments"]
        self.objects["deployments"] = [item for item in deployments if item["metadata"]["name"] != "keycloak"]
        clock, _, refusal = self.wait("cluster", lambda: self.objects.update(deployments=deployments))
        self.assertIsNone(refusal)
        self.assertEqual(len(clock.waits), 1)

    def test_a_final_refusal_ends_the_wait_at_once(self):
        self.ready_runtime()
        root, _, infrastructure, _ = self.objects["applications"]
        server = self.objects["deployments"][0]["spec"]["template"]["spec"]["containers"][0]
        container = self.objects["pods"][0]["status"]["containerStatuses"][0]
        cases = (
            (infrastructure["status"]["sync"], {"revision": "b" * 40}, "infrastructure synchronized another revision"),
            (infrastructure["spec"]["source"]["kustomize"], {"images": ["other"]}, "publisher image differs"),
            (server, {"image": "other"}, "Deployment trove-server differs"),
            (container, {"imageID": fixtures.DIGEST}, "runtime image evidence"),
            (root["spec"]["source"], {"targetRevision": "b" * 40}, "immutable|differ|candidate"),
            (self.fake.certificate_tags, {"ClusterUID": JOB_UID}, "registration|Registration"),
            (self.fake.values, {"recovery_policy": {"mode": "disposable", "window_days": None}}, "recovery policy differs"),
            (self.fake.values, {"runtime_enabled": False}, "lifecycle"),
            (self.fake.__dict__, {"certificate_version": "f" * 32}, "Certificate version changed"),
            (self.objects["clusters"][0]["status"], {"systemID": "9" * 19}, "is not the database"))
        for values, change, message in cases:
            with self.subTest(change=change), patch.dict(values, change):
                clock, _, refusal = self.wait("cluster")
                self.assertRegex(refusal or "", message)
                self.assertEqual(clock.waits, [])
            # The same refusal that only shows after a wait ends it as well.
            with self.subTest(change=change, waited=True), patch.dict(values), patch.dict(infrastructure["status"]["health"], status="Progressing"):
                def reach():
                    infrastructure["status"]["health"]["status"] = "Healthy"
                    values.update(change)

                clock, _, refusal = self.wait("cluster", reach)
                self.assertRegex(refusal or "", message)
                self.assertEqual(len(clock.waits), 1)
        with patch.object(self.operator, "verify_certificate", side_effect=setup.Stop("The certificate differs.")):
            clock, _, refusal = self.wait("cluster")
        self.assertRegex(refusal, "^The certificate differs. The change of cluster is applied; AWS.md, Planning and Applying")
        self.assertEqual(clock.waits, [])
        with patch.object(self.operator, "cluster_uid", side_effect=[fixtures.CLUSTER_UID] * 2 + [JOB_UID] * 9):
            clock, _, refusal = self.wait("cluster")
        self.assertRegex(refusal, "Cluster changed|another target")
        self.assertEqual(clock.waits, [])

    def test_the_wait_has_a_limit_and_reports_the_last_reason(self):
        self.staged()
        sync = self.objects["applications"][2]["status"]["sync"]
        sync["status"] = "OutOfSync"
        clock, output, refusal = self.wait("candidate-staging")
        self.assertEqual(clock.now, setup.SETTLE_LIMIT)
        self.assertEqual(output.count("Waiting for"), setup.SETTLE_LIMIT // setup.SETTLE_INTERVAL)
        for text in ("20 minutes", "Last reason: The Application infrastructure has not reconciled: OutOfSync", "The change of candidate-staging is applied"):
            self.assertIn(text, refusal)
        # The rerun is an ordinary stage once the cluster has settled, and refuses before that without a wait.
        clock, _, refusal = self.wait("candidate-staging", phase="prepare")
        self.assertEqual(clock.waits, [])
        self.assertIn("infrastructure has not reconciled", refusal)
        sync["status"] = "Synced"
        for phase in ("prepare", "verify"):
            clock, _, refusal = self.wait("candidate-staging", phase=phase)
            self.assertEqual((refusal, clock.waits), (None, []))

    def test_a_running_publisher_job_is_awaited_and_a_failed_one_is_named(self):
        self.ready_runtime()
        self.scheduled_publication(succeeded=1)
        self.assertIsNone(self.wait("cluster", phase="prepare")[2])
        job, pod = self.objects["jobs"][0], self.objects["pods"][-1]
        cron = self.objects["cronjobs"][0]

        def finish():
            job["status"] = {"succeeded": 1}
            pod["status"]["phase"] = "Succeeded"
            cron.pop("status", None)

        for phase, limit in (("prepare", setup.PUBLISHER_LIMIT), ("verify", setup.SETTLE_LIMIT)):
            for change in (lambda: job.update(status={"active": 1}), lambda: job.update(status={}),
                           lambda: pod["status"].update(phase="Pending"), lambda: cron.update(status={"active": [{}]})):
                change()
                clock, output, refusal = self.wait("cluster", finish, phase=phase)
                self.assertEqual((refusal, len(clock.waits)), (None, 1))
                self.assertIn("publication is running", output)
            job["status"] = {"active": 1}
            clock, _, refusal = self.wait("cluster", phase=phase)
            self.assertEqual(clock.now, limit)
            self.assertIn("publication is running", refusal)
            failed = {"failed": 1, "conditions": [{"type": "Failed", "status": "True", "reason": "BackoffLimitExceeded"}]}
            for job_status, pod_phase in ((failed, "Failed"), ({"conditions": failed["conditions"]}, "Succeeded"), ({"active": 1}, "Failed")):
                job["status"], pod["status"]["phase"] = job_status, pod_phase
                # A later run of the schedule does not hide the failure.
                with self.subTest(phase=phase, job=job_status), patch.dict(cron, status={"active": [{}]}):
                    clock, _, refusal = self.wait("cluster", phase=phase)
                    self.assertIn("Job trove-certificate-publisher-29968650 failed", refusal)
                    self.assertEqual(clock.waits, [])
            finish()

    def test_a_running_base_backup_is_awaited_before_and_after_an_apply(self):
        self.ready_runtime()
        hours = datetime.timedelta(hours=1)
        for phase, limit in (("prepare", setup.PUBLISHER_LIMIT), ("verify", setup.SETTLE_LIMIT)):
            running = backup("trove-db-now", "trove-db", hours, "running")
            self.objects["backups"] = [value for value in self.objects["backups"] if value["spec"]["cluster"]["name"] != "trove-db"]
            self.objects["backups"] += [backup("trove-db-earlier", "trove-db", 30 * hours), running]
            clock, output, refusal = self.wait("cluster", lambda: running.update(status={
                "phase": "completed", "stoppedAt": timestamp(datetime.timedelta())}), phase=phase)
            self.assertEqual((refusal, len(clock.waits)), (None, 1))
            self.assertIn("running base backup of the database trove-db", output)
            running["status"] = {"phase": "running"}
            clock, _, refusal = self.wait("cluster", phase=phase)
            self.assertEqual(clock.now, limit)
            self.assertIn("running base backup of the database trove-db", refusal)

    def test_a_refresh_of_the_root_is_no_change(self):
        self.staged()
        root = self.fake.root
        live = deepcopy(root)
        live["metadata"].update(resourceVersion="8", generation=9)
        live["status"]["reconciledAt"] = "2026-01-01T00:04:00Z"
        with patch.object(self.operator, "live_root", side_effect=lambda _: live):
            for phase in ("prepare", "verify"):
                self.assertEqual(self.wait("candidate-staging", phase=phase)[2], None)
            for values, change in ((live["spec"], {"project": "default"}), (live, {"operation": {"sync": {}}}),
                                   (live["status"]["sync"], {"status": "OutOfSync"}), (live["status"]["sync"], {"revision": "b" * 40}),
                                   (live["status"], {"health": {"status": "Degraded"}}),
                                   # A deletion that starts between the first and the last read.
                                   (live["metadata"], {"deletionTimestamp": "2026-01-01T00:04:00Z"}),
                                   (live["status"], {"operationState": {"phase": "Failed", "operation": {"sync": {
                                       "source": deepcopy(live["spec"]["source"])}}}}),
                                   (live["status"], {"conditions": [{"type": "SyncError"}],
                                                     "sync": {**live["status"]["sync"], "comparedTo": {"source": live["spec"]["source"]}}})):
                with self.subTest(change=change), patch.dict(values, change), self.assertRaisesRegex(setup.Settling, "Live root changed"):
                    self.observe("candidate-staging")
            with patch.dict(live["metadata"], uid=JOB_UID), self.assertRaisesRegex(setup.Stop, "replaced"):
                self.observe("candidate-staging")

    def test_every_refusal_after_an_apply_says_how_to_complete_the_stage(self):
        self.ready_runtime()
        for error, reason in ((setup.Stop("Final."), "Final."), (ValueError("raw marker"), setup.INVALID), (KeyError("raw marker"), setup.INVALID)):
            with patch.object(self.operator, "runtime_observation", side_effect=error):
                with self.assertRaises(setup.Stop) as refusal:
                    self.operator.runtime_check("cluster", self.config, phase="verify")
                self.assertRegex(str(refusal.exception), f"^{reason} The change of cluster is applied; AWS.md")
                self.assertNotIn("marker", str(refusal.exception))
                with self.assertRaises(type(error)) as refusal:
                    self.operator.runtime_check("cluster", self.config)
                self.assertNotIn("is applied", str(refusal.exception))

    def test_an_observation_and_a_request_are_bounded(self):
        self.ready_runtime()
        self.operator.clock = Clock()
        limits, run = [], self.commands.run.side_effect

        def hang(*args, timeout=None, **kwargs):
            if args[0] == "git":
                return b"tracked"
            if args[:2] == (sys.executable, str(setup.RUNTIME_CHECK)):
                limits.append(timeout)
                with patch("subprocess.run", side_effect=subprocess.TimeoutExpired(args, timeout, stderr=b"secret marker")):
                    return setup.Commands.run(self.commands, *args, timeout=timeout)
            return run(*args, **kwargs)

        with patch.object(self.commands, "run", side_effect=hang), redirect_stdout(io.StringIO()), \
             self.assertRaisesRegex(setup.Stop, f"did not settle.* did not finish within {setup.OBSERVATION_LIMIT} seconds") as refusal:
            self.operator.runtime_check("cluster", self.config, phase="verify")
        self.assertEqual(set(limits), {setup.OBSERVATION_LIMIT})
        self.assertGreater(len(limits), 1)
        self.assertNotIn("marker", str(refusal.exception))
        with patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0, b"", b"")) as process:
            setup.Commands.run(self.commands, "kubectl", "get", "pods")
            setup.Commands.run(self.commands, "kubectl", "--request-timeout=15s", "get", "pods")
            setup.Commands.run(self.commands, "aws", "sts")
        self.assertEqual([call.args[0] for call in process.call_args_list], [
            ("kubectl", f"--request-timeout={setup.REQUEST_TIMEOUT}s", "get", "pods"), ("kubectl", "--request-timeout=15s", "get", "pods"),
            ("aws", "sts")])

    def operation(self, app, phase, revision=None):
        """The finished operation of an Application as Argo CD reports it: a copy of the source that it synchronized."""
        source = deepcopy(app["spec"]["source"])
        source["targetRevision"] = revision or source["targetRevision"]
        app["status"].update(operationState={
            "phase": phase, "message": "one or more synchronization tasks completed unsuccessfully", "startedAt": "2026-01-01T00:00:00Z",
            "finishedAt": "2026-01-01T00:01:00Z", "operation": {"sync": {"revision": source["targetRevision"], "source": source}},
            "syncResult": {"revision": source["targetRevision"], "source": source}})
        app["status"]["sync"]["comparedTo"] = {"source": deepcopy(app["spec"]["source"])}

    def test_a_sync_that_argo_cd_gave_up_is_final(self):
        self.ready_runtime()
        error = [{"type": "SyncError", "message": f"Failed last sync attempt to [{self.e.revision}]: one or more tasks failed"}]
        for app in self.objects["applications"][:3]:
            name = app["metadata"]["name"]
            with self.subTest(name=name), patch.dict(app, status=deepcopy(app["status"])):
                self.operation(app, "Succeeded")
                self.assertIsNone(self.wait("cluster")[2])
                for phase in ("Failed", "Error"):
                    self.operation(app, phase)
                    for sync in ("Synced", "OutOfSync"):
                        app["status"]["sync"]["status"] = sync
                        clock, _, refusal = self.wait("cluster")
                        self.assertIn(f"gave up the sync of the Application {name}: {phase}", refusal)
                        self.assertEqual(clock.waits, [])
                    app["status"]["sync"]["status"] = "Synced"
                    # A failure of an earlier revision, or of an earlier configuration of this one, does not count.
                    self.operation(app, phase, "b" * 40)
                    self.assertIsNone(self.wait("cluster")[2])
                    self.operation(app, phase)
                    app["status"]["operationState"]["operation"]["sync"]["source"]["kustomize"] = {"images": ["earlier"]}
                    self.assertIsNone(self.wait("cluster")[2])
                self.operation(app, "Succeeded")
                app["status"]["conditions"] = [{"type": "OrphanedResourceWarning"}]
                self.assertIsNone(self.wait("cluster")[2])
                app["status"]["conditions"] = error
                clock, _, refusal = self.wait("cluster")
                self.assertIn(f"{name}: SyncError", refusal)
                self.assertEqual(clock.waits, [])
                # The condition of the source before the apply disappears with the next comparison.
                app["status"]["sync"]["comparedTo"]["source"]["targetRevision"] = "b" * 40
                clock, _, refusal = self.wait("cluster", lambda: (app["status"].pop("conditions"), self.operation(app, "Succeeded")))
                self.assertEqual((refusal, len(clock.waits)), (None, 1))
                # Without a source it is unknown what failed.
                for unknown in ({"operationState": {"phase": "Failed"}}, {"conditions": error}):
                    with patch.dict(app, status={"sync": {"status": "Synced", "revision": self.e.revision}, "health": {"status": "Healthy"}, **unknown}):
                        self.assertIn("gave up the sync", self.wait("cluster")[2])
                # While Argo CD retries, the operation stays.
                self.operation(app, "Running")
                app["operation"] = {"sync": {}, "retry": {"limit": 5}}
                app["status"]["operationState"]["retryCount"] = 2
                app["status"]["conditions"] = error
                clock, _, refusal = self.wait("cluster", lambda: (app.pop("operation"), app["status"].pop("conditions"),
                                                                  self.operation(app, "Succeeded")))
                self.assertEqual((refusal, len(clock.waits)), (None, 1))

    def failed_operator_job(self):
        """The state of the site whose operator Job is refused: the root only waits for its child, as Argo CD reports it."""
        root, apps, *_ = self.objects["applications"]
        root["status"]["health"]["status"] = "Progressing"
        self.operation(root, "Succeeded")
        self.operation(apps, "Failed")
        apps["status"]["sync"]["status"] = "OutOfSync"
        apps["status"]["operationState"].update(retryCount=5, syncResult={**apps["status"]["operationState"]["syncResult"], "resources": [
            {"kind": "ConfigMap", "name": "trove-server-config", "status": "Synced", "hookPhase": "Succeeded", "message": "serverside-applied"},
            {"kind": "Job", "name": "trove-database-operator", "hookPhase": "Failed", "message": "Job has reached the specified backoff limit"}]})
        pods = []
        for index, exits in enumerate(((0, 1), (0, 1), None)):
            pod = item(f"trove-database-operator-{index}", spec={"containers": []}, status={"phase": "Failed"})
            pod["metadata"].update(creationTimestamp=f"2026-01-01T00:0{index}:00Z", ownerReferences=[
                {"kind": "Job", "name": "trove-database-operator" if exits else "other", "uid": JOB_UID, "controller": True}])
            pod["status"].update(initContainerStatuses=[
                {"name": name, "state": {"terminated": {"exitCode": code, "reason": "Error" if code else "Completed"}}}
                for name, code in zip(("initialize-schema", "provision-inference"), exits or (1, 1))],
                containerStatuses=[{"name": "grant-runtime", "state": {"waiting": {"reason": "PodInitializing"}}}])
            pods.append(pod)
        self.objects["pods"] = [*pods, *self.objects["pods"]]
        self.logs["trove-database-operator-1", "provision-inference"] = (
            "[ INFO ] Server configuration complete.\n"
            "[ WARNING ] Inference credential write refused by the secret store with ResourceExistsException.\n"
            "[ WARNING ] The secret store refused an inference credential write; the next run writes again.\n")
        return root, apps

    def test_a_failed_child_ends_the_wait_behind_a_progressing_root(self):
        self.ready_runtime()
        root, apps = self.failed_operator_job()
        # The root stays Progressing for as long as the child is out of sync, so waiting for it took the whole limit.
        apps["operation"] = {"sync": {}, "retry": {"limit": 5}}
        state = apps["status"]["operationState"]
        state["phase"] = "Running"
        clock, output, refusal = self.wait(
            "cluster", lambda: None, lambda: None, lambda: (apps.pop("operation"), state.update(phase="Failed")))
        self.assertEqual(len(clock.waits), 3)
        self.assertEqual(refusal.splitlines(), [
            "Argo CD gave up the sync of the Application apps: Failed. Correct the cause and sync it again.",
            "Job trove-database-operator: Job has reached the specified backoff limit",
            "Container provision-inference of Pod trove-database-operator-1: Error, exit code 1.",
            "  [ INFO ] Server configuration complete.",
            "  [ WARNING ] Inference credential write refused by the secret store with ResourceExistsException.",
            "  [ WARNING ] The secret store refused an inference credential write; the next run writes again.",
            "The change of cluster is applied; AWS.md, Planning and Applying, describes how to complete the stage."])
        # While Argo CD retries, the cause appears once.
        self.assertEqual(output.count("Argo CD retries the failed sync of the Application apps, retry 5."), 3)
        self.assertEqual(output.count("ResourceExistsException"), 1)

    def test_a_child_is_final_only_with_the_source_that_the_root_gave_it(self):
        self.ready_runtime()
        root, apps = self.failed_operator_job()
        sync = root["status"]["sync"]
        child = {"kind": "Application", "name": "apps", "status": "Synced"}
        with patch.dict(root, operation={"sync": {}}), patch.dict(sync, status="OutOfSync"):
            # The root still synchronizes an earlier wave and has not yet reached this child.
            for resources in ([], [{**child, "status": "OutOfSync"}], [{**child, "name": "infrastructure"}]):
                root["status"]["resources"] = resources
                self.assertIn("root-aws has not reconciled: operation running", self.wait("cluster")[2])
            root["status"]["resources"] = [child]
            clock, _, refusal = self.wait("cluster")
            self.assertIn("gave up the sync of the Application apps", refusal)
            self.assertEqual(clock.waits, [])
            # The comparison is from before the change.
            sync["comparedTo"]["source"]["targetRevision"] = "b" * 40
            self.assertIn("root-aws has not reconciled: operation running", self.wait("cluster")[2])

    def test_a_failed_root_does_not_make_the_earlier_failure_of_a_child_final(self):
        self.ready_runtime()
        root, apps = self.failed_operator_job()
        self.operation(root, "Failed")
        root["status"]["sync"]["status"] = "OutOfSync"
        root["status"]["resources"] = [{"kind": "Application", "name": "apps", "status": "OutOfSync"}]
        clock, _, refusal = self.wait("cluster")
        self.assertEqual(clock.waits, [])
        self.assertIn("Application root-aws: Failed", refusal)
        self.assertNotIn("Application apps", refusal)
        root["status"]["resources"][0]["status"] = "Synced"
        self.assertRegex(self.wait("cluster")[2], "(?s)Application apps: Failed.*Application root-aws: Failed")

    def test_a_wrong_source_is_final_while_argo_cd_retries(self):
        self.ready_runtime()
        root, apps = self.failed_operator_job()
        apps["operation"] = {"sync": {}}
        apps["status"]["operationState"]["phase"] = "Running"
        self.assertIn("retries the failed sync", self.wait("cluster")[2])
        with patch.object(self.operator, "candidate_matches", side_effect=setup.Stop("another candidate")):
            clock, _, refusal = self.wait("cluster")
        self.assertIn("another candidate", refusal)
        self.assertEqual(clock.waits, [])

    def test_the_plan_refuses_the_same_given_up_syncs_as_the_apply(self):
        self.ready_runtime()
        traefik = self.objects["applications"][-1]
        traefik["status"] = {"operationState": {"phase": "Failed"}}
        for phase in ("prepare", "verify"):
            with self.assertRaisesRegex(setup.Stop, "gave up the sync of the Application traefik"):
                self.observe("cluster", phase)

    def test_every_application_is_checked_and_the_root_comes_last(self):
        self.ready_runtime()
        root, apps, _, traefik = self.objects["applications"]
        traefik["status"] = {"operationState": {"phase": "Failed", "message": "one or more objects failed to apply",
            "syncResult": {"source": {"repoURL": ""}, "sources": deepcopy(traefik["spec"]["sources"])}}}
        clock, _, refusal = self.wait("cluster")
        self.assertRegex(refusal, "gave up the sync of the Application traefik: Failed.*\none or more objects failed to apply\n")
        self.assertEqual(clock.waits, [])
        self.operation(root, "Failed")
        self.assertRegex(self.wait("cluster")[2], "(?s)Application traefik: Failed.*Application root-aws: Failed")
        self.operation(root, "Succeeded")
        traefik["status"]["operationState"]["syncResult"]["sources"][0]["targetRevision"] = "earlier"
        self.assertIsNone(self.wait("cluster")[2])

    def test_a_failure_report_shows_no_credential(self):
        self.ready_runtime()
        _, apps = self.failed_operator_job()
        failed, *_ = [entry for entry in apps["status"]["operationState"]["syncResult"]["resources"] if entry["kind"] == "Job"]
        pod = self.objects["pods"][1]
        for name in setup.write_aws_secrets.NAMES:
            generated = str(setup.write_aws_secrets.generate(name))
            values = runtime.re.findall(r"[A-Za-z0-9+/=_-]{40,}", generated)
            self.assertTrue(values, name)
            for value in values:
                for line in (value, f"x {value}.", f"'{value}'", generated):
                    self.assertNotIn(value, runtime.redacted(line))
        for line, shown in (
                ("a" * 43 + " b", "[redacted] b"), ("password=short next", "password=[redacted] next"),
                ('"secret" : "short",', '"secret" : [redacted],'),
                ('KEYCLOAK_CLIENT_SECRET="aaaa bbbb" next', "KEYCLOAK_CLIENT_SECRET=[redacted] next"),
                ("password='aaaa bbbb", "password=[redacted]"), (r'\"password\": \"aa bb\", \"x\": 1', r'\"password\": [redacted], \"x\": 1'),
                ("secret value Ab1.8Q~xYz-abcdefghi.JKLmnoPQRst", "secret value [redacted]"),
                ("Authorization: Bearer abcDEFghiJKLmno", "Authorization: Bearer [redacted]"),
                ("token: basic YWJjOmRlZg==, next", "token: [redacted] [redacted], next"),
                ("de.adorsys.keycloak.config.exception.ImportProcessingException: x",
                 "de.adorsys.keycloak.config.exception.ImportProcessingException: x"),
                ("x " * 495 + "a" * 39 + "b" * 39, ("x " * 150)), ("a" * 1_000_000, "[redacted]"), ("postgres://user:short@host/db", "[redacted]"),
                ("Key (email)=(someone@example.test) exists", "Key (email)=([redacted]) exists"),
                ("\x1b[31m ResourceAlreadyExistsException\x00", "[31m ResourceAlreadyExistsException"), ("é" * 400, "é" * 300)):
            self.assertEqual(runtime.redacted(line), shown)
        # What names a credential is hidden with its whole value.
        for hidden in ("aa bb", r"aa\"bb cc", "aa'bb"):
            for line in (f'"password": "{hidden}", "x": 1', f'"keyBase64":"{hidden}", "x": 1', f'client-secret-value = "{hidden}", "x": 1',
                         f'passphrase="{hidden}", "x": 1', f'credentials: "{hidden}", "x": 1', f'Bearer "{hidden}", "x": 1'):
                shown = runtime.redacted(line)
                self.assertTrue(shown.endswith('[redacted], "x": 1'), shown)
                shown = runtime.redacted(runtime.json.dumps(line))
                self.assertTrue(shown.endswith(r'[redacted], \"x\": 1"'), shown)
        self.assertEqual(runtime.redacted("Basic 'aa bb' x"), "Basic [redacted] x")
        self.assertEqual(runtime.redacted('"Authorization": "Bearer aa", "x"'), '"Authorization": "Bearer [redacted]", "x"')
        for line in ("clientSecret=aa", "SecretString: aa", "secretData=aa", "accessKey=aa", "TROVE_API_TOKEN_FILE=aa", "credential: aa"):
            self.assertRegex(runtime.redacted(line), r"[:=] ?\[redacted\]$")
        for line in ("tokens=aa", "passwords: aa", "secrets=[aa, bb]", "password1=aa", "PGPASSWORD2: aa", "tokenId: aa", "keyId=aa",
                     "apiKeyV2=aa", 'keyring: {"primary": "aa", "x": "bb"}', "secretKeyBase=aa", "credentialsJson=aa", "clientSecretV1Ids: aa"):
            self.assertRegex(runtime.redacted(line), r"[:=] ?\[redacted\]$")
        # YAML and JSON that name a credential are left out, and an argument follows its option.
        left_out = f"[{runtime.LEFT_OUT}"
        prefix_of_logger = "2026-12-25T10:00:00.000Z ERROR 1 --- [           main] d.a.k.config.KeycloakConfigRunner        : "
        for entry, shown in (
                ('{"name":"DB_PASSWORD","value":"aa bb"}', left_out), ('{"value":"aa bb","name":"DB_PASSWORD"}', left_out),
                ('{"name": "API_TOKEN", "optional": true, "value": "aa"}', left_out), ('{"clientSecret": "aa"}', left_out),
                ("- name: KC_DB_PASSWORD value: aa", f"- {left_out}"), ("- value: aa name: KC_DB_PASSWORD", f"- {left_out}"),
                ("{Name:DB_PASSWORD Value:aa,bb ValueFrom:nil}", left_out), ('["--client-secret", "aa bb"]', left_out),
                ("--password aa next", "--password [redacted] next"), ("--db-password 'aa bb' next", "--db-password [redacted] next"),
                ("-token aa", "-token [redacted]"), ('clientSecret: "aa"', "clientSecret: [redacted]")):
            self.assertEqual(runtime.redacted("ERROR " + entry), "ERROR " + shown)
            escaped = "ERROR " + entry
            for _ in range(3):
                escaped = runtime.json.dumps(escaped)
                hidden = runtime.redacted(escaped)
                self.assertNotRegex(hidden, r"\b(aa|bb)\b")
                self.assertRegex(hidden, rf"\[redacted\]|{runtime.re.escape(runtime.LEFT_OUT)}")
        # The name and the value can stand in different lines of a log or a message.
        for text, shown in (
                ("before\n- name: DB_PASSWORD\n  value: aa bb\nERROR after", ["before", f"[2 lines of {left_out[1:]}", "ERROR after"]),
                ("before\n- value: aa\n  name: DB_PASSWORD\nafter", ["before", f"[2 lines of {left_out[1:]}", "after"]),
                ("name: DB_PASSWORD\nvalue: aa", [f"[2 lines of {left_out[1:]}"]),
                ("env:\n  - name: LOG\n    value: debug\n\n  - name: DB_TOKEN\n    value: >-\n      aa\n      bb", [f"[8 lines of {left_out[1:]}"]),
                ('Cannot apply {\n  "name": "DB_PASSWORD",\n  "value": "aa"\n}\nafter', ["Cannot apply {", f"[3 lines of {left_out[1:]}", "after"]),
                ("args:\n- --db-password\n- aa", [f"[3 lines of {left_out[1:]}"]),
                ("ERROR env name: DB_PASSWORD\n  value: aa", [f"ERROR env {left_out}", f"[1 lines of {left_out[1:]}"]),
                ('ERROR password: "cc\naa bb" next', ["ERROR password: [redacted] next"]),
                ("env:\n- name: LOG\n  value: debug", ["env:", "- name: LOG", "value: debug"]),
                ("ERROR:  password authentication failed\nDETAIL:  Role x", ["ERROR: password authentication failed", "DETAIL: Role x"])):
            self.assertEqual(runtime.redacted_lines(text), shown)
            self.assertEqual(runtime.redacted(text), " ".join(shown))
        # Every line of a log can carry its time and level.
        for before in ("2026-12-25T10:00:00.000Z ", "2026-12-25 10:00:00,123 ERROR ", "2026-12-25T10:00:00.000Z [ERROR] ", prefix_of_logger):
            self.assertEqual(runtime.redacted_lines(f"{before}- name: DB_PASSWORD\n{before}  value: aa\n{before}after"),
                             [f"[2 lines of {left_out[1:]}", " ".join(f"{before}after".split())])
        for line in ('{"name":"keycloak","value":"on"}',
                     "unknown option --verbose given", "the --password option is missing", "--realm trove --token"):
            shown = runtime.redacted(line)
            self.assertEqual(shown, line.replace("--password option", "--password [redacted]"))
        # The cause of a failure stays readable.
        prefix = prefix_of_logger
        for cause in ("HTTP 400 Bad Request", "de.adorsys.keycloak.config.exception.ImportProcessingException: Cannot create client",
                      '"Unable to parse the realm file"', "Cannot update realm 'trove': Conflict", "Connection refused (keycloak: Connection refused)"):
            self.assertEqual(runtime.redacted(prefix + cause), " ".join((prefix + cause).split()))
        self.assertEqual(runtime.redacted(prefix + 'Cannot parse "secret": "aa bb"'), " ".join(prefix.split()) + ' Cannot parse "secret": [redacted]')
        for line in ("not authorized to perform: secretsmanager:CreateSecret on resource", "keycloak: Connection refused",
                     "secretsmanager: ResourceExistsException", "Inference credential write refused by the secret store with ResourceExistsException."):
            self.assertEqual(runtime.redacted(line), line)
        for text in ("\\" * 5000, 'password="' + "\\" * 5000, r"password=\"" + "\\" * 5000, "key-" * 5000, "keyidsv1" * 5000, "key" + "ids" * 5000, "bearer " * 5000):
            runtime.redacted(text)
        # The realm file with the client secret can follow an error of the import.
        failed["name"] = "keycloak-config-cli"
        pod["metadata"]["ownerReferences"][0]["name"] = "keycloak-config-cli"
        state = pod["status"]["containerStatuses"][0] = {"name": "keycloak-config-cli", "state": {"terminated": {"exitCode": 1, "reason": "Error"}}}
        pod["status"]["initContainerStatuses"] = []
        self.logs[pod["metadata"]["name"], "keycloak-config-cli"] = (
            "2026-01-01 INFO 1 --- [main] Importing\n2026-01-01 ERROR 1 --- [main] Unable to parse file 'realm.json'\n"
            '  "secret": "client-secr\n  et-part"\n')
        refusal = self.wait("cluster")[2]
        self.assertIn("  2026-01-01 ERROR 1 --- [main] Unable to parse file 'realm.json'\n"
                      f"  [2 lines of {runtime.LEFT_OUT}\nThe change of", refusal)
        # The limit of the log can cut YAML after the name of a credential.
        self.logs[pod["metadata"]["name"], "keycloak-config-cli"] = "  value: short ERROR\n" + "ERROR line\n" * (runtime.LOG_TAIL - 1)
        refusal = self.wait("cluster")[2]
        self.assertIn("ERROR line", refusal)
        self.assertNotIn("short", refusal)
        with patch.object(runtime, "LOG_LINES", runtime.LOG_TAIL):
            self.assertNotIn("short", self.wait("cluster")[2])
        state["name"] = "sidecar"
        self.assertIn("Its log is not shown.", self.wait("cluster")[2])
        state["name"] = "grant-runtime"
        self.logs[pod["metadata"]["name"], "grant-runtime"] = setup.Settling("kubectl failed")
        self.assertIn("Its log could not be read.", self.wait("cluster")[2])
        state["state"] = {"waiting": {"reason": "ImagePullBackOff"}}
        self.assertIn("grant-runtime of Pod trove-database-operator-1: ImagePullBackOff.", self.wait("cluster")[2])
        pod["status"] = None
        self.assertRegex(self.wait("cluster")[2], "(?s)gave up the sync of the Application apps.*Its Pods could not be read.")

    def test_the_containers_whose_log_is_shown_are_those_of_the_hook_jobs(self):
        infrastructure = setup.INFRA
        text = "".join((infrastructure / path).read_text() for path in (
            "database-operator/job.yaml", "apps/components/inference-provider/provision-inference.yaml",
            "infrastructure/base/keycloak/keycloak-config-cli-job.yaml"))
        for container in runtime.LOGGED:
            self.assertRegex(text, rf"(?m)^\s*(- )?name: {container}$")

    def test_an_ended_repetition_of_a_completed_sync_is_no_failure(self):
        self.ready_runtime()
        for app in self.objects["applications"][:3]:
            with self.subTest(name=app["metadata"]["name"]), patch.dict(app, status=deepcopy(app["status"])):
                self.operation(app, "Failed")
                state = app["status"]["operationState"]
                state["message"] = "Operation terminated"
                completed = {"revision": self.e.revision, "source": deepcopy(app["spec"]["source"])}
                earlier = deepcopy(completed)
                earlier["source"]["targetRevision"] = "b" * 40
                app["status"]["history"] = [earlier, completed]
                self.assertIsNone(self.wait("cluster")[2])
                # Nothing shows that the hooks of the current source ran.
                for history in (None, [], [earlier], [completed, earlier], [{"revision": self.e.revision}]):
                    with patch.dict(app["status"], history=history):
                        self.assertIn("gave up the sync", self.wait("cluster")[2])
                for message in (None, "one or more tasks failed", "Operation terminated (retried 2 times).",
                                "Operation terminated, triggered by controller sync timeout"):
                    with patch.dict(state, message=message):
                        self.assertIn("gave up the sync", self.wait("cluster")[2])
                # Out of sync, Argo CD does not repeat it, so the stage needs another sync.
                app["status"]["sync"]["status"] = "OutOfSync"
                self.assertIn("has not reconciled: OutOfSync", self.wait("cluster")[2])
                app["status"]["conditions"] = [{"type": "SyncError", "message": "Failed last sync attempt to [x]: Operation terminated"}]
                self.assertIn("gave up the sync", self.wait("cluster")[2])

    def test_only_a_refused_sync_makes_its_condition_final(self):
        self.ready_runtime()
        for app in self.objects["applications"][:3]:
            with self.subTest(name=app["metadata"]["name"]), patch.dict(app, status=deepcopy(app["status"])):
                self.operation(app, "Succeeded")
                app["status"]["conditions"] = [{"type": "SyncError", "message": "etcdserver: request timed out"}]
                self.assertIsNone(self.wait("cluster")[2])
                app["status"]["sync"]["status"] = "OutOfSync"
                clock, _, refusal = self.wait("cluster", lambda: app["status"]["sync"].update(status="Synced"))
                self.assertEqual((refusal, len(clock.waits)), (None, 1))
                for message in (None, "Skipping sync attempt to [x]: auto-sync will wipe out all resources"):
                    app["status"]["conditions"][0]["message"] = message
                    self.assertIn("SyncError", self.wait("cluster")[2])

    def test_a_closed_root_whose_sync_failed_is_refused_after_its_apply(self):
        self.staged(inactive=True)
        self.operation(self.fake.root, "Failed")
        clock, _, refusal = self.wait("cluster-closed")
        self.assertIn("gave up the sync of the Application root-aws", refusal)
        self.assertEqual(clock.waits, [])
        # Another candidate can be the correction, so it may still be staged.
        self.assertIsNone(self.wait("candidate-staging", phase="prepare")[2])

    def test_a_refusal_of_the_registry_is_final(self):
        self.ready_runtime()
        read = self.requests.side_effect
        for code in (401, 403, 404):
            self.requests.side_effect = runtime.urllib.error.HTTPError("https://ghcr.io/x", code, "secret marker", {}, io.BytesIO(b""))
            clock, _, refusal = self.wait("cluster")
            self.assertRegex(refusal, rf"^The image registry refused a pinned image \(HTTP {code}\)")
            self.assertEqual(clock.waits, [])
        for code in (429, 500, 503):
            self.requests.side_effect = runtime.urllib.error.HTTPError("https://ghcr.io/x", code, "secret marker", {}, io.BytesIO(b""))
            clock, output, refusal = self.wait("cluster", lambda: setattr(self.requests, "side_effect", read))
            self.assertEqual((refusal, len(clock.waits)), (None, 1))
            self.assertIn(f"HTTP {code}", output)

    def test_an_unanswered_registry_is_asked_again(self):
        self.ready_runtime()
        read = self.requests.side_effect
        self.requests.side_effect = runtime.urllib.error.URLError("timed out")
        clock, output, refusal = self.wait("cluster", lambda: setattr(self.requests, "side_effect", read))
        self.assertEqual((refusal, len(clock.waits)), (None, 1))
        self.assertIn("registry did not answer", output)

    def test_only_messages_of_the_observer_are_shown(self):
        warning = b"/tool.py:1: DeprecationWarning: secret marker\n  import tool\n"
        for code, diagnostic, shown in ((1, b"Refused: A refusal.\n", "A refusal."), (1, b"Traceback\nsecret marker", None), (1, b"", None),
                                        (2, b"secret marker", None), (1, warning + b"Refused: A refusal.\n" + warning, "A refusal."),
                                        (75, warning + b"Refused: A rollout.\n" + warning, "A rollout."), (75, warning, None),
                                        (76, warning + b"Refused: A publication.\n", "A publication.")):
            failure = setup.CommandFailed("python3 observer failed.", code, diagnostic)
            with self.subTest(code=code, diagnostic=diagnostic), patch.object(self.commands, "run", side_effect=[b"tracked", failure]), \
                 self.assertRaises(setup.Stop) as refusal:
                self.operator.runtime_observation("cluster", self.config, phase="verify", first_use_job_uid=None)
            self.assertEqual(str(refusal.exception), shown or "python3 observer failed.")
            self.assertIs(type(refusal.exception), {75: setup.Settling, 76: setup.Running}.get(code, setup.Stop))
        for tool, kind in (("kubectl", setup.Settling), ("python3", setup.CommandFailed), ("aws", setup.CommandFailed)):
            with patch("subprocess.run", return_value=subprocess.CompletedProcess([], 1, b"", b"secret marker")), \
                 self.assertRaises(setup.Stop) as refusal:
                setup.Commands.run(self.commands, tool, "get")
            self.assertIs(type(refusal.exception), kind)
            self.assertNotIn("marker", str(refusal.exception))

    def test_cli_redacts_raw_error(self):
        with patch.object(setup, "Environment", side_effect=ValueError("raw marker")), \
             redirect_stdout(io.StringIO()) as out, redirect_stderr(io.StringIO()) as error:
            self.assertEqual(runtime.main(["--descriptor", "unused", "--stage", "refresh", "--phase", "verify"]), 1)
        self.assertEqual(out.getvalue(), "")
        self.assertNotIn("raw marker", error.getvalue())


class CompletionTests(unittest.TestCase):
    """Setup plans, applies and observes in real directories. Only the cluster, AWS and OpenTofu are simulated."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        read = Path.read_bytes
        self.fixture = fixture = RuntimeTests()
        fixture.directory = Path(temporary.name).resolve()
        fixture.read_other = read
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        fixture.ready_runtime()
        self.operator, self.e, self.fake = fixture.operator, fixture.e, fixture.fake
        self.e.ledger()
        for path, data in fixture.files.items():
            path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            path.write_bytes(data)
        fixture.files.clear()
        self.e.activation_record["certificate"].update(leaf_sha256=fixtures.CERT_FINGERPRINT)
        self.fake.versions.update({name: name[0] * 32 for name in setup.write_aws_secrets.NAMES
                                   if name not in setup.write_aws_secrets.KEYRINGS})
        self.fake.current_plan = fixtures.plan(fixtures.initial_change(), fixtures.root_change(
            ["update"], before=self.fake.root, after=self.fake.root,
            before_manifest=self.manifest(), after_manifest=self.manifest()))
        fixture.commands.tofu = self.tofu
        fixture.commands.verified_tofu = lambda root, action, path, *args, **options: (
            fixtures.FakeCommands.verified_tofu(self, root, action, path, *args, **options))
        self.verified_calls, self.marker, self.applies = [], ["update"], []
        # What the approved root renders. `test_the_root_renders_the_specs_of_its_children` covers the rendering itself.
        root, *children = fixture.objects["applications"]
        rendered = {app["metadata"]["name"]: setup.unpaused_spec(deepcopy(app["spec"])) for app in children}
        self.operator.rendered_specs = Mock(return_value=rendered)

    def manifest(self):
        return fixtures.root_document(self.e.revision)

    def tofu(self, root, *args):
        if args[0] == "apply":
            self.applies.append([item["address"] for item in self.fake.current_plan["resource_changes"]
                                 if item["change"]["actions"] != ["no-op"]])
            if self.applies[-1]:
                self.fake.state_versions["aws-cluster"] = "applied"
                self.on_apply()
            return b""
        if args == ("state", "pull"):
            self.assertEqual(root, "aws-cluster")
            return setup.encode({"resources": self.fixture.resources})
        answer = self.fake.tofu(root, *args)
        if args[0] == "plan":
            marker = self.fake.current_plan["resource_changes"][-1]
            self.assertEqual(marker["address"], "terraform_data.certificate_activation[0]")
            marker["change"]["actions"] = self.marker
        return answer

    def stage(self, name, *changes):
        """Plan and apply the cluster stage with a new record. Return the record, the waits and the refusal."""
        record = self.e.work / name
        record.mkdir(mode=0o700)
        clock = self.operator.clock = Clock(*changes)
        refusal = None
        with self.fixture.observer_process(), redirect_stdout(io.StringIO()):
            self.operator.plan("cluster", record)
            self.assertEqual(clock.waits, [])
            try:
                self.operator.apply("cluster", record, setup.sha((record / "approval.json").read_bytes()))
            except setup.Stop as error:
                refusal = str(error)
        return record, clock, refusal

    def test_a_cluster_stage_that_did_not_settle_is_completed_without_a_change(self):
        service, = self.fixture.objects["services"]
        address = service["status"]
        # The site is already public before the first plan. Its apply takes the address of the load balancer away.
        self.on_apply = lambda: service.update(status={"loadBalancer": {}})
        first, clock, refusal = self.stage("first")
        self.assertEqual(clock.now, setup.SETTLE_LIMIT)
        self.assertRegex(refusal, "did not settle.*load balancer.*has no address.*The change of cluster is applied; AWS.md")
        self.assertTrue((first / "apply-started").exists())
        self.assertFalse((first / "apply-completed").exists())
        # Nothing starts while the reason remains, and the used approval only repeats the check.
        with self.assertRaisesRegex(setup.Stop, "has no address"):
            self.stage("early")
        self.assertRegex(self.repeat(first)[1], "did not settle.*has no address")
        self.assertEqual(len(self.applies), 1)
        service["status"] = address
        for change in self.fake.current_plan["resource_changes"]:
            change["change"]["actions"] = ["no-op"]
        self.marker = ["no-op"]
        second, clock, refusal = self.stage("second")
        self.assertEqual((refusal, clock.waits), (None, []))
        self.assertTrue((second / "apply-completed").exists())
        self.assertEqual(setup.read_object((second / "approval.json").read_bytes())["changes"], [])
        self.assertEqual(self.applies, [["kubernetes_manifest.root", "terraform_data.certificate_activation[0]"], []])
        self.assertEqual(self.fake.state_versions["aws-cluster"], "applied")

    def repeat(self, record, *changes):
        """Repeat the apply of a record. Return its output and refusal."""
        self.operator.clock = Clock(*changes)
        with self.fixture.observer_process(), redirect_stdout(io.StringIO()) as out:
            try:
                self.operator.apply("cluster", record, setup.sha((record / "approval.json").read_bytes()))
            except setup.Stop as error:
                return out.getvalue(), str(error)
        return out.getvalue(), None

    def test_the_same_apply_completes_a_stage_after_its_sync_was_given_up(self):
        root, apps, *_ = self.fixture.objects["applications"]
        healthy = deepcopy(apps["status"])
        self.on_apply = self.fixture.failed_operator_job
        record, clock, refusal = self.stage("first")
        self.assertEqual(clock.waits, [])
        self.assertIn("ResourceExistsException", refusal)
        self.assertEqual(self.fixture.patches, [])

        def synchronize():
            apps.pop("operation")
            apps["status"] = healthy
            root["status"]["health"]["status"] = "Healthy"

        output, refusal = self.repeat(record, lambda: None, synchronize)
        self.assertIsNone(refusal, output)
        source, policy = apps["spec"]["source"], apps["spec"]["syncPolicy"]
        self.assertEqual(self.fixture.patches, [("apps", {"operation": {
            "sync": {"source": source, "prune": True, "syncOptions": policy["syncOptions"]},
            "initiatedBy": {"username": "trove-deployment"}, "retry": policy["retry"]}})])
        self.assertIn("Started the sync of the Application apps again.", output)
        # The failure before the restart is no retry.
        self.assertNotIn("retries", output)
        self.assertTrue((record / "apply-completed").exists())
        self.assertEqual(len(self.applies), 1)
        self.assertRegex(self.repeat(record)[1], "already used")

    def test_the_repeat_restarts_only_a_failed_root_whose_child_has_the_earlier_source(self):
        root, apps, *_ = self.fixture.objects["applications"]
        healthy = [deepcopy(app["status"]) for app in (root, apps)]
        source, pods = apps["spec"]["source"], self.fixture.objects["pods"]

        def fail():
            """The root failed before it reached the child, whose hook Jobs belong to the earlier candidate."""
            self.fixture.objects["pods"] = list(pods)
            self.fixture.failed_operator_job()
            self.fixture.operation(root, "Failed")
            root["status"]["sync"]["status"] = "OutOfSync"
            root["status"]["resources"] = [{"kind": "Application", "name": "apps", "status": "OutOfSync"}]
            apps["spec"]["source"] = {**deepcopy(source), "targetRevision": "b" * 40}
            self.fixture.operation(apps, "Failed")

        def synchronize():
            root.pop("operation")
            root["status"], apps["status"] = deepcopy(healthy)
            apps["spec"].update(source=source, syncPolicy=policy)

        policy = apps["spec"]["syncPolicy"]
        self.on_apply = fail
        for name, automated in (("on", policy["automated"]), ("off", {"prune": True, "enabled": False})):
            with self.subTest(child_sync=name):
                self.fixture.patches.clear()
                apps["spec"]["syncPolicy"] = policy
                record, _, refusal = self.stage(name)
                self.assertIn("Application root-aws: Failed", refusal)
                apps["spec"]["syncPolicy"] = {**policy, "automated": automated}
                output, refusal = self.repeat(record, synchronize)
                self.assertIsNone(refusal, output)
                self.assertEqual([patched for patched, _ in self.fixture.patches], ["root-aws"])
                self.assertTrue((record / "apply-completed").exists())

    def test_a_repeated_apply_refuses_a_changed_site_and_starts_nothing(self):
        root, apps, *_ = self.fixture.objects["applications"]
        self.on_apply = self.fixture.failed_operator_job
        record, _, _ = self.stage("first")
        ledger = self.e.ledger()
        applied, = ledger.glob("applied-*")
        for values, change in ((self.fake.state_versions, {"aws-cluster": "later"}), (self.fake.state_versions, {"aws": "later"}),
                               (self.fake.versions, {"server-credentials": "z" * 32}), (root["metadata"], {"uid": JOB_UID}),
                               (root["spec"], {"project": "default"}), (root["spec"]["source"], {"targetRevision": "b" * 40})):
            with self.subTest(change=change), patch.dict(values, change):
                self.assertRegex(self.repeat(record)[1], "changed after the apply; plan again")
        for app in (root, apps):
            for automated in (None, {"prune": True, "selfHeal": True, "enabled": False}):
                with patch.dict(app["spec"]["syncPolicy"], automated=automated), \
                     patch.object(self.operator, "applied_state", return_value=setup.read_object(applied.read_bytes())["state"]):
                    self.assertRegex(self.repeat(record)[1], "Automated sync of .* is off")
        for path, message in ((record / "review.txt", "Review changed"), (record / "approval.json", "not issued"), (self.e.path, "changed")):
            data = path.read_bytes()
            path.write_bytes(data + b" ")
            self.assertRegex(self.repeat(record)[1], message)
            path.write_bytes(data)
        self.assertEqual((self.fixture.patches, len(self.applies)), ([], 1))

    def test_a_repeated_apply_restarts_only_the_specs_of_the_applied_root(self):
        apps = self.fixture.objects["applications"][1]
        self.on_apply = self.fixture.failed_operator_job
        record, _, _ = self.stage("first")
        # Someone changed the failed Application, whose operation then used the changed source as well.
        source = apps["spec"]["source"]
        with patch.dict(apps["spec"]["syncPolicy"], automated={"prune": False, "selfHeal": True}):
            self.assertRegex(self.repeat(record)[1], r"live spec differs.*apps \(syncPolicy\).*No sync was started")
        for change in ({"targetRevision": "b" * 40}, {"path": "TroveInfrastructure/apps/other"}):
            with self.subTest(change=change), patch.dict(apps["spec"], source={**source, **change}), \
                 patch.object(setup, "synchronizes_spec", return_value=True):
                self.assertRegex(self.repeat(record)[1], r"live spec differs from the one that the applied root.*names: apps \(source\)")
        # The operation takes its options from the live policy.
        for change, name in (({"syncPolicy": {**apps["spec"]["syncPolicy"], "syncOptions": ["Force=true", "Replace=true"]}}, "syncPolicy"),
                             ({"destination": {"namespace": "other"}}, "destination")):
            with self.subTest(change=change), patch.dict(apps["spec"], change):
                self.assertRegex(self.repeat(record)[1], rf"names: apps \({name}\)")
        with patch.dict(self.fixture.objects["clusters"][0]["status"], systemID="9" * 19):
            self.assertRegex(self.repeat(record)[1], "is not the database")
        self.assertEqual((self.fixture.patches, len(self.applies)), ([], 1))

    def test_an_apply_whose_record_was_lost_is_not_repeated(self):
        def refresh(actions):
            return {"address": setup.ACTIVATION_REFRESH, "change": {"actions": actions, "before": {}, "after": {}}}

        for name, left in (("empty", []), ("refresh", [refresh(["update"])])):
            with self.subTest(left=name):
                self.on_apply, self.marker = lambda: None, ["update"]
                changes = self.fake.current_plan["resource_changes"]
                approved = deepcopy(changes)
                changes.append(refresh(["update"]))
                self.applies.clear()
                with patch.object(self.operator, "record_applied", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
                    self.stage(name)
                record = self.e.work / name
                self.assertEqual((len(self.applies), (record / "apply-completed").exists()), (1, False))
                self.marker = ["no-op"]
                for change in changes:
                    change["change"]["actions"] = ["no-op"]
                changes[:] = [change for change in changes if change["address"] != setup.ACTIVATION_REFRESH] + left
                # The live root is not the applied one.
                with patch.dict(self.fixture.objects["applications"][0]["spec"], project="default"):
                    self.assertRegex(self.repeat(record)[1], "applied specification differs")
                output, refusal = self.repeat(record)
                self.assertIsNone(refusal, output)
                self.assertIn("Everything approved is applied", output)
                self.assertEqual(len(self.applies), 1)
                self.assertTrue((record / "apply-completed").exists())
                changes[:] = approved

    def interrupted(self):
        """A cluster stage whose apply ends after OpenTofu has changed the state, but not the root."""
        lost = [True]

        def end():
            if lost:
                lost.pop()
                raise setup.Stop("OpenTofu apply of aws-cluster failed (exit 1).")

        self.on_apply = end
        record, _, refusal = self.stage("interrupted")
        self.assertIn("exit 1", refusal)
        self.assertTrue((record / "apply-started").exists())
        self.assertEqual(list(self.e.ledger().glob("applied-*")), [])
        return record

    def test_the_same_apply_finishes_an_interrupted_one(self):
        record = self.interrupted()
        output, refusal = self.repeat(record)
        self.assertIsNone(refusal, output)
        self.assertIn("was interrupted. Planning what is left", output)
        self.assertEqual(self.applies[0], self.applies[1])
        self.assertTrue((record / "apply-completed").exists())
        self.assertRegex(self.repeat(record)[1], "already used")

    def test_an_interrupted_apply_is_not_finished_under_other_conditions(self):
        record = self.interrupted()
        for values, change in ((self.fake.state_versions, {"aws": "later"}), (self.fake.versions, {"server-credentials": "z" * 32}),
                               (self.fixture.objects["applications"][0]["metadata"], {"uid": JOB_UID})):
            with self.subTest(change=change), patch.dict(values, change):
                self.assertRegex(self.repeat(record)[1], "changed since the approval; plan again")
        with patch.dict(self.fixture.objects["clusters"][0]["status"], systemID="9" * 19):
            self.assertRegex(self.repeat(record)[1], "is not the database")
        # The public stage opens only with healthy archives of both databases, also when it finishes an interrupted apply.
        hours = datetime.timedelta(hours=1)
        for name in PRIMARIES:
            others = [value for value in self.fixture.objects["backups"] if value["spec"]["cluster"]["name"] != name]
            for own, message in (([backup(f"{name}-earlier", name, 3 * hours), backup(f"{name}-now", name, hours, "failed")],
                                  f"{name}, {name}-now, failed"),
                                 ([backup(f"{name}-old", name, 50 * hours)], f"{name} has no base backup from the last 26 hours"),
                                 ([backup(f"{name}-old", name, 50 * hours), backup(f"{name}-now", name, hours, "running")],
                                  f"running base backup of the database {name}")):
                with self.subTest(backups=[value["metadata"]["name"] for value in own]), \
                     patch.dict(self.fixture.objects, backups=others + own):
                    self.assertRegex(self.repeat(record)[1], message)
            primary = f"pod/{PRIMARIES[name]}"
            with self.subTest(database=name, archiving="failed"), patch.dict(self.fixture.archiving, {primary: b"f\n"}):
                self.assertRegex(self.repeat(record)[1], f"{name} does not archive its WAL")
            with self.subTest(database=name, volume="full"), patch.dict(self.fixture.volumes, {primary: VOLUME % (8000000, 2000000)}):
                self.assertRegex(self.repeat(record)[1], f"volume of the database {name} is 80 percent full")
            # A backup that fails while the rest is planned.
            plan, failed = self.fake.tofu, backup(f"{name}-during-plan", name, datetime.timedelta(0), "failed")

            def failing(root, *args):
                if args[0] == "plan":
                    self.fixture.objects["backups"].append(failed)
                return plan(root, *args)

            with self.subTest(database=name, failed="during the plan"), patch.object(self.fake, "tofu", side_effect=failing):
                self.assertRegex(self.repeat(record)[1], f"{name}, {name}-during-plan, failed")
            self.fixture.objects["backups"].remove(failed)
            self.assertEqual(len(self.applies), 1)
        with patch.dict(self.fixture.objects["objectstores"][0]["metadata"], uid="12345678-1234-1234-1234-123456789ccc"):
            self.assertRegex(self.repeat(record)[1], "archive configuration or identity changed since the approval")
        for extra in (fixtures.change(["update"], "helm_release.argocd"), {"address": "terraform_data.site_values", "change": {
                "actions": ["no-op"], "before": {"input": {"public_access": "false"}}, "after": {"input": {"public_access": "true"}}}}):
            self.fake.current_plan["resource_changes"].append(extra)
            self.assertRegex(self.repeat(record)[1], "differs from the approved changes; plan again")
            self.fake.current_plan["resource_changes"].remove(extra)
        self.assertEqual(len(self.applies), 1)
        # Another apply of the cluster replaces an unfinished approval.
        own = self.e.last_cluster_apply.read_bytes()
        self.e.begin_cluster_apply({}, "d" * 32)
        self.assertRegex(self.repeat(record)[1], "not the last recorded apply of the cluster; plan again")
        self.e.last_cluster_apply.write_bytes(own)
        self.assertIsNone(self.repeat(record)[1])

    def test_a_restart_reads_an_application_again_that_changed(self):
        traefik = self.fixture.objects["applications"][-1]
        self.fixture.failed_operator_job()
        traefik["status"] = {"operationState": {"phase": "Failed"}}
        for source in traefik["spec"]["sources"]:
            source.setdefault("targetRevision", "1.0.0")
        self.operator.rendered_specs.return_value["traefik"] = setup.unpaused_spec(deepcopy(traefik["spec"]))
        run, lost = self.fixture.commands.run.side_effect, [True]

        def conflict(*args, **kwargs):
            if args[3] == "patch" and lost:
                lost.pop()
                raise setup.Conflict("kubectl --kubeconfig failed (exit 1). Error from server (Conflict): changed")
            return run(*args, **kwargs)

        with patch.object(self.operator.c, "run", side_effect=conflict), redirect_stdout(io.StringIO()):
            self.operator.restart_given_up_syncs(self.fixture.config)
        self.assertEqual([name for name, _ in self.fixture.patches], ["traefik", "apps"])
        sync = self.fixture.patches[0][1]["operation"]["sync"]
        self.assertNotIn("source", sync)
        self.assertEqual(sync["sources"], traefik["spec"]["sources"])
        self.assertEqual(sync["revisions"], ["1.0.0", self.e.revision])
        with patch.object(self.operator.c, "run", side_effect=lambda *args, **_: conflict(*args) if args[3] == "get" else lost.append(1) or conflict(*args)), \
             self.assertRaisesRegex(setup.Stop, "could not be started again"):
            apps = self.fixture.objects["applications"][1]
            apps.pop("operation")
            self.operator.restart_given_up_syncs(self.fixture.config)
        # The real runner classifies the answers. Only a conflict is followed by another patch.
        commands, answers = setup.Commands(None), []

        def real(*args, **kwargs):
            if args[3] != "patch":
                return run(*args, **kwargs)
            with patch.object(setup.subprocess, "run", return_value=subprocess.CompletedProcess(args, 1, b"", answers[0])) as started:
                try:
                    return commands.run(*args, **kwargs)
                finally:
                    attempts.extend(started.call_args_list)

        for answer, count, reason in ((b"Error from server (Conflict): changed", 3, "could not be started again"),
                                      (b"Error from server (Forbidden): no", 1, "Forbidden"),
                                      (b"Unable to connect to the server: net/http: TLS handshake timeout", 1, "did not answer in time")):
            attempts, answers[:] = [], [answer]
            with self.subTest(answer=answer), patch.object(self.operator.c, "run", side_effect=real), self.assertRaisesRegex(setup.Stop, reason):
                self.operator.restart_given_up_syncs(self.fixture.config)
            self.assertEqual(len(attempts), count)

    def test_a_cluster_stage_completes_when_the_site_settles_during_the_wait(self):
        service, = self.fixture.objects["services"]
        address = service["status"]
        self.on_apply = lambda: service.update(status={"loadBalancer": {}})
        record, clock, refusal = self.stage("first", lambda: None, lambda: service.update(status=address))
        self.assertEqual((refusal, len(clock.waits)), (None, 2))
        self.assertTrue((record / "apply-completed").exists())


if __name__ == "__main__":
    unittest.main()
