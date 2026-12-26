# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Plan or apply one serialized TLS bootstrap through aws-operator.sh.

Use --create-store --first-use once before infrastructure planning. Record the returned
ARN independently. For cluster bootstrap supply the setup kubeconfig and independently
verified kube-system UID. Keep issuance and consumers gated until registration. After
the first publication, plan again with the pinned version, fingerprint, public roots,
approved Job identity, candidate.json and server-amd64.json from its verified publication.
An uncertain apply retains the S3 lock. For a populated, unregistered store without
surviving legacy targets, supply separately approved retained authorization with the
exact account, environment, region, hostname, ARN, generation, cluster UID, version and
fingerprint and immutable publisher role ID. Generation-annotated targets without a matching independent intent refuse.
For an interrupted operation, reconcile the lock independently and pin the pending
--resume-intent with the original authorization on a fresh plan and apply.
Confirmed intent is registered:<generation>:<cluster UID>:<serving Secret UID>:<empty|ready>.
First-use readiness retains a pending ready:<proof SHA-256> until verification succeeds.
An existing target without its independent UID record requires independent recovery.

--end-registration ends the registration of a removed runtime, before the next one
is created. Pass the former generation, the current version, fingerprint and public
roots, and a --record path outside the repository. The certificate must be valid and
its registration confirmed and "ready". The EKS cluster and every publisher role of
the environment must be gone and the closed store policy must be in place. The tool
saves the registration in that file and then removes its five tags. It never writes
or deletes a certificate version. A repeat with the same record completes an
interrupted end. The next runtime imports the pair with a retained authorization.
When a publisher wrote the current version, that authorization must also contain
"ended_registration", the complete content of that record.
"""

import argparse
import base64
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import uuid

from cryptography import x509
from cryptography.x509.verification import Store

from aws_certificate import (CertificateStore, GENERATION, INTENT, ISSUED, ISSUER, REGISTRATION, Refused, SERVING, UID,
                             VERSION, confirmed_registration_intent, require, unique_fields)
from certificate_publisher_identity import (GENERATION_PATTERN, ROLE_ID_PATTERN, issuer_name, verify_identity, verify_retained_policy)
import repeated_reads
import runtime_images


NAME = "tls-certificate"
LOCK_KEY = "operator-locks/tls-registration.lock"
PUBLISHER = "trove-certificate-publisher"
COMMAND = ["./TroveServer", "publish-certificate"]
SERVER_REPOSITORY = "ghcr.io/schmiedmayerlab/trove-server"
SHA = r"sha256:[0-9a-f]{64}"
# The Applications whose automated sync would start the controllers again, the root first, because it synchronizes the others.
PAUSED_APPLICATIONS = ("root-aws", "infrastructure", "cert-manager", "external-secrets-operator")
# Per namespace, the controllers that must stop and the admission webhook, with its service account, that may keep
# running. Argo CD compares the Application infrastructure with a server-side dry run, which fails without the webhooks.
# Their service accounts cannot write to the namespace trove and have no AWS role.
LEGACY_OPERATORS = {
    "cert-manager": (("cert-manager", "cert-manager-cainjector"), "cert-manager-webhook", "cert-manager-webhook"),
    "external-secrets": (("external-secrets-operator", "external-secrets-operator-cert-controller"),
                         "external-secrets-operator-webhook", "external-secrets-webhook"),
}


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def owned(item, kind, uids):
    """Whether the one owner of the object is its controller and has this kind and one of these UIDs."""
    refs = item["metadata"].get("ownerReferences", [])
    return (len(refs) == 1 and refs[0].get("controller") is True and refs[0]["apiVersion"] == "apps/v1"
            and refs[0]["kind"] == kind and refs[0]["uid"] in uids)


def start(command, body=None, *, pass_fds=()):
    return subprocess.run(command, input=json.dumps(body).encode() if body else None, pass_fds=pass_fds,
                          capture_output=True, timeout=45, check=False)


def run(command, call):
    try:
        result = repeated_reads.repeat(command, call)
    except repeated_reads.Unanswered as error:
        raise Refused(str(error)) from None
    require(result.returncode == 0, "Operator command failed. Reconcile state before retrying.")
    if result.stdout.strip():
        return json.loads(result.stdout, object_pairs_hook=unique_fields)


def tags(values):
    return json.dumps([{"Key": key, "Value": value} for key, value in values.items()])


def approved_json(path, expected_hash):
    require(path and re.fullmatch("[0-9a-f]{64}", expected_hash or ""), "Pin the reviewed record and its SHA-256.")
    value = path.read_bytes()
    require(hashlib.sha256(value).hexdigest() == expected_hash, "Reviewed record changed.")
    return json.loads(value, object_pairs_hook=unique_fields)


def save_new(path, value):
    """Save a private file completely or not at all, and never over an existing one."""
    with tempfile.NamedTemporaryFile(dir=path.parent) as output:
        output.write(json.dumps(value, indent=2, sort_keys=True).encode())
        output.flush()
        os.fsync(output.fileno())
        os.link(output.name, path)
    directory = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def check_ended_registration(tags, generation=None):
    """Accept only a complete, confirmed and ready registration.

    While it is empty, the first publication was not verified, so its outcome needs independent recovery.
    """
    require(isinstance(tags, dict) and tags.keys() == REGISTRATION | {INTENT} and all(isinstance(v, str) for v in tags.values())
            and re.fullmatch(GENERATION_PATTERN, tags["ActiveGeneration"]) and generation in (None, tags["ActiveGeneration"])
            and re.fullmatch(UID, tags["ClusterUID"]) and re.fullmatch(UID, tags["ServingSecretUID"])
            and tags["ServingBootstrap"] == "ready" and tags[INTENT] == confirmed_registration_intent(tags),
            "Expected the complete, confirmed and ready registration of the former generation.")


def actions(state):
    if "create_store" in state:
        return ["Create empty tls-certificate store"]
    if "remaining" in state:
        return ([] if state["recorded"] else ["Save the former registration"]) + [
            f"Remove the tag {name}" for name in sorted(state["remaining"])]
    changes = [] if state["namespace"] else ["Create trove namespace"]
    for name in (ISSUED, SERVING):
        if state[name] is None:
            changes.append(f"Create {name}")
        elif state[name].get("legacy"):
            changes.append(f"Migrate {name} annotations")
    desired = "ready" if state["version"] else "empty"
    if not state["registration"]:
        changes.append(f"Register verified generation and target as {desired}")
    elif state["registration"]["ServingBootstrap"] != desired:
        changes.append("Mark first publication ready")
    if state.get("intent_pending"):
        if state["intent"] != state["intent_pending"]:
            changes.insert(0, "Record independent bootstrap intent")
        changes.append("Confirm independent bootstrap intent")
    return changes


class Bootstrap:
    def __init__(self, args):
        self.args = a = args
        require(re.fullmatch("[a-z][a-z0-9]{1,15}", a.environment) and a.environment != "tlsrehearsal"
                and re.fullmatch("[0-9]{12}", a.account) and re.fullmatch("[a-z0-9-]+", a.region)
                and len(a.hostname) <= 253 and "." in a.hostname and not a.hostname.startswith("tlsrehearsal.")
                and all(re.fullmatch("[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?", part) for part in a.hostname.split(".")),
                "Invalid trusted environment, hostname, region or account.")
        self.cluster = f"trove-{a.environment}"
        self.base = {"Environment": a.environment, "Hostname": a.hostname, "managed-by": "external-secrets"}
        self.bucket = f"{self.cluster}-tofu-state-{a.account}"
        self.site = dict(environment=a.environment, account=a.account, region=a.region, hostname=a.hostname,
                         lock_bucket=self.bucket, lock_key=LOCK_KEY)
        self.ended = None
        self.pending = a.resume_intent
        require(a.resume_intent is None or (a.resume_intent and not a.create_store),
                "A pending intent can only resume the original bootstrap.")
        require(not a.end_registration or not (a.first_use or a.create_store), "Only a populated store has a registration to end.")
        proof = (a.first_use_job, a.first_use_job_uid, a.server_image, a.candidate, a.candidate_sha256,
                 a.server_platform_record, a.server_platform_record_sha256, a.server_platform)
        if any(proof):
            require(all(proof) and not a.first_use and not a.create_store
                    and re.fullmatch("[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", a.first_use_job)
                    and re.fullmatch(UID, a.first_use_job_uid)
                    and re.fullmatch(r"ghcr\.io/schmiedmayerlab/trove-server@sha256:[0-9a-f]{64}", a.server_image),
                    "Pin the authorized first-use Job name, UID and immutable server image together.")
            candidate = approved_json(a.candidate, a.candidate_sha256)
            platform = approved_json(a.server_platform_record, a.server_platform_record_sha256)
            server = candidate["images"]["server"]
            revision, run_id, attempt = (candidate["sourceRevision"], candidate["run"], candidate["attempt"])
            require(type(candidate["schemaVersion"]) is int and candidate["schemaVersion"] == 1
                    and re.fullmatch("[0-9a-f]{40}", revision)
                    and re.fullmatch("[1-9][0-9]*", run_id) and re.fullmatch("[1-9][0-9]*", attempt)
                    and candidate["tag"] == f"sha-{revision}-{run_id}-{attempt}"
                    and server["repository"] == SERVER_REPOSITORY
                    and a.server_image == f"{SERVER_REPOSITORY}@{server['digest']}"
                    and a.server_platform == "linux/amd64"
                    and re.fullmatch(SHA, server["platforms"]["amd64"])
                    and platform["digest"] == server["platforms"]["amd64"],
                    "Publication record does not identify the approved server and selected EKS platform.")
            descriptors = [entry for entry in platform["manifests"] if entry.get("platform", {}).get("os") == "linux"
                           and entry["platform"].get("architecture") == "amd64"]
            require(len(descriptors) == 1 and re.fullmatch(SHA, descriptors[0]["digest"]),
                    "Publication record has no unique Linux/amd64 runtime manifest.")
            manifest_digest = descriptors[0]["digest"]
            config_digest = None
            if a.server_runtime_manifest:
                raw = a.server_runtime_manifest.read_bytes()
                require("sha256:" + hashlib.sha256(raw).hexdigest() == manifest_digest,
                        "Runtime manifest bytes differ from the verified platform descriptor.")
                manifest = json.loads(raw, object_pairs_hook=unique_fields)
                require(manifest["schemaVersion"] == 2 and re.fullmatch(SHA, manifest["config"]["digest"]),
                        "Runtime manifest has no verified image configuration.")
                config_digest = manifest["config"]["digest"]
            self.image_identities = runtime_images.image_identities(SERVER_REPOSITORY, server["digest"], manifest_digest, config_digest)
            self.site.update(first_use_job=a.first_use_job, first_use_job_uid=a.first_use_job_uid, server_image=a.server_image)
            self.site.update(candidate_sha256=a.candidate_sha256, server_platform_record_sha256=a.server_platform_record_sha256,
                             server_platform=a.server_platform, server_runtime_digests=sorted(filter(None, (manifest_digest, config_digest))))
        else:
            require(not a.server_runtime_manifest, "Runtime manifest requires first-use publication evidence.")
        if a.first_use:
            require(a.fingerprint is None and a.trust_roots is None, "First use requires empty history.")
        else:
            require(a.trust_roots and re.fullmatch("[0-9a-f]{64}", a.fingerprint or "")
                    and re.fullmatch("[a-zA-Z0-9-]{32,64}", a.version), "Pin the version, fingerprint and public roots.")
        if a.create_store:
            require(a.first_use and all(v is None for v in (a.arn, a.generation, a.cluster_uid, a.kubeconfig, a.publisher_role_id)),
                    "Store creation is separate from cluster registration and requires explicit first use.")
            require(not a.retained_authorization and not a.retained_authorization_sha256, "Unexpected retained authorization.")
            return
        if a.end_registration:
            require(a.record and re.fullmatch(GENERATION_PATTERN, a.generation or "") and not any(proof)
                    and all(v is None for v in (a.kubeconfig, a.cluster_uid, a.publisher_role_id, a.resume_intent,
                                                a.retained_authorization, a.retained_authorization_sha256)),
                    "Ending a registration requires the former generation and a record path, and no cluster or publisher.")
            self.record = a.record.resolve()
            require(not self.record.is_relative_to(Path(__file__).resolve().parents[2]), "Keep the record outside the repository.")
            require(self.record.parent.is_dir(), "The directory of the record does not exist.")
            self.open_store()
            self.site.update(arn=a.arn, generation=a.generation, version=a.version, fingerprint=a.fingerprint)
            return
        require(a.record is None, "A record path is only for the end of a registration.")
        require(a.kubeconfig and re.fullmatch(UID, a.cluster_uid or "")
                and re.fullmatch(GENERATION_PATTERN, a.generation or "")
                and a.generation.lower() != "disabled" and re.fullmatch(ROLE_ID_PATTERN, a.publisher_role_id or ""),
                "Pin the kubeconfig, cluster UID, generation and immutable publisher role ID.")
        self.open_store()
        self.site.update(arn=a.arn, generation=a.generation, cluster_uid=a.cluster_uid,
                         version=a.version, fingerprint=a.fingerprint, publisher_role_id=a.publisher_role_id)
        expected = {k: self.site[k] for k in ("environment", "account", "region", "hostname", "arn", "generation",
                                             "cluster_uid", "version", "fingerprint", "publisher_role_id")}
        self.seed = digest(expected)
        if a.retained_authorization or a.retained_authorization_sha256:
            require(not a.first_use and not a.first_use_job, "Retained authorization is only for unregistered legacy material.")
            approval = approved_json(a.retained_authorization, a.retained_authorization_sha256)
            self.ended = approval.pop("ended_registration", None)
            if self.ended is not None:
                former = self.ended["registration"]
                check_ended_registration(former)
                require(former["ActiveGeneration"] != a.generation and former["ClusterUID"] != a.cluster_uid,
                        "An ended registration belongs to another generation and cluster.")
                # retained() compares the history with the store. The record may have used other reviewed roots.
                same = ("environment", "account", "region", "hostname", "lock_bucket", "lock_key", "arn", "version", "fingerprint")
                require(self.ended == {key: self.site[key] for key in same} | {
                            "generation": former["ActiveGeneration"], "registration": former,
                            "roots_sha256": self.ended["roots_sha256"], "history_sha256": self.ended["history_sha256"]},
                        "The ended registration belongs to another certificate or store.")
            require(approval == dict(expected, authorization="register-retained-unregistered-certificate"),
                    "Retained authorization differs from this exact registration.")
            self.site["retained_authorization_sha256"] = a.retained_authorization_sha256

    def open_store(self):
        roots = None
        if self.args.trust_roots:
            pem = self.args.trust_roots.read_bytes()
            roots = Store(x509.load_pem_x509_certificates(pem))
            self.site["roots_sha256"] = hashlib.sha256(pem).hexdigest()
        self.store = self.check_store(self.args.arn, roots)

    def check_store(self, arn, roots=None):
        a = self.args
        require(arn and arn.startswith(f"arn:aws:secretsmanager:{a.region}:{a.account}:secret:"),
                "Pin the exact store in the approved region and account.")
        return CertificateStore(arn, a.hostname, roots, a.environment)

    def aws(self, *args):
        command = ["aws", "--region", self.args.region, "--output", "json", *args]
        return run(command, lambda: start(command))

    def operator(self):
        a, env = self.args, os.environ
        require(env.get("TROVE_ENVIRONMENT") == a.environment and env.get("AWS_REGION") == env.get("AWS_DEFAULT_REGION") == a.region
                and env.get("AWS_CONFIG_FILE") == env.get("AWS_SHARED_CREDENTIALS_FILE") == os.devnull
                and env.get("AWS_SESSION_TOKEN") and not any(key.startswith("AWS_ENDPOINT_URL") for key in env),
                "Run through the isolated provisioning operator.")
        caller = self.aws("sts", "get-caller-identity")
        role = f"arn:aws:sts::{a.account}:assumed-role/{self.cluster}-deployer/"
        require(caller.get("Account") == a.account and re.fullmatch(role + r"[\w+=,.@-]+", caller.get("Arn", "")),
                "Unexpected provisioning account or role.")

    def bucket_call(self, operation, *args, object_key=True):
        key_args = ("--key", LOCK_KEY) if object_key else ()
        return self.aws("s3api", operation, "--bucket", self.bucket, "--expected-bucket-owner", self.args.account,
                        *key_args, *args)

    def check_bucket(self):
        require(self.bucket_call("get-bucket-versioning", object_key=False)["Status"] == "Enabled",
                "The environment state bucket must be versioned.")
        region = self.bucket_call("get-bucket-location", object_key=False)["LocationConstraint"]
        require({None: "us-east-1", "EU": "eu-west-1"}.get(region, region) == self.args.region,
                "The state bucket belongs to a different region.")

    def acquire(self):
        self.lock_token = str(uuid.uuid4())
        # The token is nonsecret. AWS CLI requires a seekable file for PutObject.
        with tempfile.NamedTemporaryFile() as body:
            body.write(self.lock_token.encode("ascii"))
            body.flush()
            receipt = self.bucket_call("put-object", "--if-none-match", "*", "--body", body.name,
                                       "--metadata", json.dumps({"owner": self.lock_token}))
        self.lock_etag, self.lock_version = receipt["ETag"], receipt["VersionId"]
        require(self.lock_etag and self.lock_version not in ("", "null", None), "Unconfirmed lock acquisition.")
        self.confirm_lock()

    def confirm_lock(self):
        current = self.bucket_call("head-object")
        require(current["ETag"] == self.lock_etag and current["VersionId"] == self.lock_version
                and current["Metadata"] == {"owner": self.lock_token}, "Registration lock ownership changed.")

    def release(self):
        self.confirm_lock()
        receipt = self.bucket_call("delete-object", "--if-match", self.lock_etag)
        require(receipt.get("DeleteMarker") is True and receipt.get("VersionId") not in ("", "null", None),
                "Registration lock release was not confirmed.")

    def get_secret_value(self, *, SecretId, VersionId, VersionStage):
        value = self.aws("secretsmanager", "get-secret-value", "--secret-id", SecretId, "--version-id", VersionId,
                         "--version-stage", VersionStage)
        require(value["Name"] == NAME and value["VersionStages"] == [VersionStage] and "SecretBinary" not in value,
                "Unexpected certificate response.")
        return value

    def store_tags(self, arn):
        info = self.aws("secretsmanager", "describe-secret", "--secret-id", arn)
        require(info["ARN"] == arn and info["Name"] == NAME and "DeletedDate" not in info
                and info.get("RotationEnabled", False) is False, "Unexpected, rotating or retiring certificate store.")
        return info, unique_fields([(tag["Key"], tag["Value"]) for tag in info["Tags"]])

    def version_history(self, arn, info):
        """Accept only settled versions, of which the pinned one is current."""
        a = self.args
        listing = self.aws("secretsmanager", "list-secret-version-ids", "--secret-id", arn, "--include-deprecated",
                           "--no-paginate", "--max-results", "100")
        require(listing["ARN"] == arn and listing["Name"] == NAME and not listing.get("NextToken")
                and isinstance(listing["Versions"], list), "Incomplete certificate history.")
        history = unique_fields([(item["VersionId"], item.get("VersionStages", [])) for item in listing["Versions"]])
        labels = unique_fields([(stage, version) for version, stages in history.items() for stage in stages])
        require(all(re.fullmatch("[a-zA-Z0-9-]{32,64}", v) and isinstance(s, list) for v, s in history.items())
                and {v: s for v, s in history.items() if s} == info.get("VersionIdsToStages", {})
                and labels.keys() <= {"AWSCURRENT", "AWSPREVIOUS"} and labels.get("AWSCURRENT") == a.version
                and (not a.first_use or not history),
                "Unexpected current version, pending candidate or uncertain certificate history.")
        if "AWSPREVIOUS" in labels:
            dates = {item["VersionId"]: datetime.fromisoformat(item["CreatedDate"]) for item in listing["Versions"]}
            previous = labels["AWSPREVIOUS"]
            require(previous != a.version and dates[previous] <= dates[a.version], "Certificate history moved backwards.")
        return history, labels

    def retained(self, arn):
        a = self.args
        info, values = self.store_tags(arn)
        registration = {k: values[k] for k in REGISTRATION if k in values}
        intent = values.get(INTENT)
        require(values == self.base | registration | ({INTENT: intent} if intent is not None else {})
                and (not registration or registration.keys() == REGISTRATION),
                "Incorrect certificate store tags or incomplete registration.")
        require(not registration or intent, "Missing registration intent. Independent recovery required.")
        if intent is not None:
            require(isinstance(intent, str) and intent, "Invalid bootstrap intent.")
            if intent.startswith("registered:"):
                require(registration and intent == confirmed_registration_intent(registration),
                        "Registration metadata was lost or replaced. Independent recovery required.")
            else:
                require(intent == self.pending, "Pin the pending intent for an authorized resume.")
                if intent.startswith("ready:"):
                    require(registration and a.first_use_job and re.fullmatch("ready:[0-9a-f]{64}", intent),
                            "Readiness confirmation requires the original first-use publication proof.")
                else:
                    require((a.first_use and intent == "empty:" + self.seed)
                            or (a.retained_authorization and intent == "retained:" + self.seed)
                            or (not a.first_use and re.fullmatch("legacy:" + UID + ":" + self.seed, intent)),
                            "Bootstrap intent differs from the approved environment or seed.")
        if registration:
            require(registration["ActiveGeneration"] == a.generation and registration["ClusterUID"] == a.cluster_uid,
                    "Registration differs. End the registration of a removed runtime before the next bootstrap.")
            require(registration["ServingBootstrap"] in ("empty", "ready")
                    and (not a.first_use or registration["ServingBootstrap"] == "empty"), "Invalid bootstrap state.")
        require(not a.first_use_job or registration, "First-use Job requires an existing registration.")
        history, labels = self.version_history(arn, info)
        require(self.ended is None or self.ended["history_sha256"] == digest(history),
                "The certificate history changed after the registration was ended.")
        if a.first_use:
            self.data = {"tls.crt": "", "tls.key": ""}
        else:
            require((registration.get("ServingBootstrap") != "empty" and not (intent or "").startswith("ready:"))
                    or len(history) == 1,
                    "First publication requires one confirmed version.")
            pair = self.store.read(self, a.version)
            require(pair.fingerprint == a.fingerprint, "Unexpected certificate fingerprint.")
            initial_version = hashlib.sha256("\n".join((a.arn, a.hostname, "first-use", pair.chain)).encode()).hexdigest()
            publisher_versions = {initial_version}
            if "AWSPREVIOUS" in labels:
                publisher_versions.add(hashlib.sha256("\n".join((a.arn, a.hostname, labels["AWSPREVIOUS"], pair.chain)).encode()).hexdigest())
            require(registration or self.ended or a.version not in publisher_versions, "Publisher registration was lost. Independent recovery required.")
            if registration.get("ServingBootstrap") == "empty" or a.first_use_job:
                require(a.first_use_job and a.version == initial_version, "Expected the deterministic first-use version and Job proof.")
            self.data = {k: base64.b64encode(v.encode("ascii")).decode() for k, v in
                         (("tls.crt", pair.chain), ("tls.key", pair.key))}
        return registration, digest(history), intent

    def connect(self):
        a, name = self.args, self.cluster
        eks = self.aws("eks", "describe-cluster", "--name", name)["cluster"]
        endpoint, ca = eks["endpoint"], eks["certificateAuthority"]["data"]
        require(eks["arn"] == f"arn:aws:eks:{a.region}:{a.account}:cluster/{name}" and eks["name"] == name
                and eks["status"] == "ACTIVE" and re.fullmatch(r"https://[A-Za-z0-9.-]+", endpoint)
                and isinstance(ca, str) and ca,
                "Unexpected EKS cluster.")
        config = json.loads(a.kubeconfig.read_bytes(), object_pairs_hook=unique_fields)
        address = {"server": endpoint, "certificate-authority-data": ca}
        vpc = eks["resourcesVpcConfig"]
        require(vpc["endpointPrivateAccess"] is True and type(vpc["endpointPublicAccess"]) is bool,
                "Unexpected EKS endpoint access mode.")
        if not vpc["endpointPublicAccess"]:
            address.update(server="https://127.0.0.1:8443", **{"tls-server-name": endpoint[8:]})
        role = name + "-deployer"
        auth = {"apiVersion": "client.authentication.k8s.io/v1beta1", "command": "aws",
                "args": ["eks", "get-token", "--region", a.region, "--cluster-name", name, "--output", "json"]}
        require(config == {"apiVersion": "v1", "kind": "Config", "current-context": name,
                           "clusters": [{"name": name, "cluster": address}],
                           "contexts": [{"name": name, "context": {"cluster": name, "user": role}}],
                           "users": [{"name": role, "user": {"exec": auth}}]}, "Kubeconfig differs from EKS or setup.")
        self.issuer = issuer_name(a.region, eks["identity"]["oidc"]["issuer"])
        self.config = json.dumps(config).encode()
        return digest(config)

    def kube(self, *args, body=None):
        def call():
            # Pin the validated credential-free config for the child. Only stdin carries the Secret.
            # The child empties the pipe, so each attempt gets its own.
            read, write = os.pipe()
            try:
                with os.fdopen(write, "wb") as pipe:
                    require(len(self.config) <= 4096, "Unexpected kubeconfig size.")
                    pipe.write(self.config)
                return start(["kubectl", "--kubeconfig", f"/dev/fd/{read}", "--request-timeout=20s", *args, "-o", "json"],
                             body, pass_fds=(read,))
            finally:
                os.close(read)

        return run(["kubectl", *args], call)

    def check_publisher_identity(self):
        a = self.args
        try:
            arn = verify_identity(self.aws, arn=a.arn, environment=a.environment, hostname=a.hostname,
                                  generation=a.generation, issuer=self.issuer, role_id=a.publisher_role_id)
            verify_retained_policy(self.aws, arn=a.arn, environment=a.environment, role_id=a.publisher_role_id)
        except (ValueError, KeyError, TypeError):
            raise Refused("The generation-specific publisher identity or retained store fence differs.") from None
        require(self.site.setdefault("publisher_role_arn", arn) == arn, "The publisher role changed.")

    def check_writers(self, registered):
        role = self.cluster + "-secret-reader"
        policies = self.aws("iam", "list-role-policies", "--role-name", role)
        attached = self.aws("iam", "list-attached-role-policies", "--role-name", role)
        policy = self.aws("iam", "get-role-policy", "--role-name", role, "--policy-name", "secret-reader")
        statements = policy["PolicyDocument"]["Statement"]
        require(policies["PolicyNames"] == ["secret-reader"] and attached["AttachedPolicies"] == []
                and not policies.get("IsTruncated") and not attached.get("IsTruncated")
                and policy["RoleName"] == role and policy["PolicyName"] == "secret-reader" and len(statements) == 1
                and statements[0]["Effect"] == "Allow" and statements[0]["Action"] == "secretsmanager:GetSecretValue"
                and "NotAction" not in statements[0],
                "The legacy secret reader must have only its read policy.")
        for kind in ("pushsecrets.external-secrets.io", "externalsecrets.external-secrets.io", "certificates.cert-manager.io"):
            if self.kube("get", "crd", kind, "--ignore-not-found") is None:
                continue
            for item in self.kube("get", kind, "-n", "trove")["items"]:
                name, spec = item["metadata"]["name"], item["spec"]
                if kind.startswith("pushsecrets"):
                    raise Refused("Disarm the legacy certificate saver before bootstrap.")
                if kind.startswith("externalsecrets"):
                    require(name != "trove-main-tls-restore" and spec.get("target", {}).get("name", name) not in (ISSUED, SERVING),
                            "Disarm the legacy certificate restore before bootstrap.")
                elif name == ISSUER["cert-manager.io/certificate-name"] or spec["secretName"] in (ISSUED, SERVING):
                    require(registered and name == ISSUER["cert-manager.io/certificate-name"] and spec["secretName"] == ISSUED
                            and spec["dnsNames"] == [self.args.hostname] and spec["issuerRef"] ==
                            {"name": "letsencrypt-prod", "kind": "ClusterIssuer", "group": "cert-manager.io"},
                            "Disarm the legacy or unexpected certificate writer before bootstrap.")

    def check_legacy_disarm(self):
        # Removing a Certificate/PushSecret alone does not stop a controller
        # already reconciling it. Pause the dedicated controller applications
        # and verify that the controllers and their pods actually stopped.
        # A plan changes nothing. It only pins the Applications, so the pause can start after the approval.
        evidence, applying = {}, self.args.action == "apply"
        for application in PAUSED_APPLICATIONS:
            app = self.kube("get", "application", application, "-n", "argocd", "--ignore-not-found")
            if app is not None and applying:
                automated = app["spec"].get("syncPolicy", {}).get("automated")
                require((automated is None or automated.get("enabled") is False) and not app.get("operation")
                        and app.get("status", {}).get("operationState", {}).get("phase") not in ("Running", "Terminating"),
                        "Pause legacy controller reconciliation before migration.")
            evidence[application] = app["metadata"]["uid"] if app else None
        if not applying:
            return evidence
        for namespace, (controllers, webhook, account) in LEGACY_OPERATORS.items():
            deployments = self.kube("get", "deployments", "-n", namespace)["items"]
            jobs = self.kube("get", "jobs", "-n", namespace)["items"]
            replicasets = self.kube("get", "replicasets", "-n", namespace)["items"]
            pods = self.kube("get", "pods", "-n", namespace)["items"]
            webhooks = [deploy for deploy in deployments if deploy["metadata"]["name"] == webhook]
            require(all(deploy["metadata"]["name"] in controllers and deploy["spec"].get("replicas", 1) == 0
                        and not deploy.get("status", {}).get("replicas") for deploy in deployments if deploy not in webhooks)
                    and all(deploy["spec"]["template"]["spec"].get("serviceAccountName") == account for deploy in webhooks),
                    "Stop legacy controller deployments before migration. Only the admission webhooks may run.")
            require(not self.kube("get", "statefulsets,daemonsets,cronjobs", "-n", namespace)["items"]
                    and all(any(c["type"] in ("Complete", "Failed") and c["status"] == "True"
                                for c in job.get("status", {}).get("conditions", [])) for job in jobs)
                    and all(owned(item, "Deployment", {deploy["metadata"]["uid"] for deploy in deployments}) for item in replicasets),
                    "Remove unexpected workloads from the operator namespaces before migration.")
            # A pod belongs to the webhook through its ReplicaSet. Its name and labels prove nothing.
            revisions = {item["metadata"]["uid"] for item in replicasets
                         if owned(item, "Deployment", {deploy["metadata"]["uid"] for deploy in webhooks})}
            require(all(pod.get("status", {}).get("phase") in ("Succeeded", "Failed")
                        or owned(pod, "ReplicaSet", revisions) and pod["spec"].get("serviceAccountName") == account
                        for pod in pods),
                    "Stop legacy controller pods before migration. Only the pods of the admission webhooks may run.")
        return evidence

    @staticmethod
    def publisher_pod(spec):
        return spec.get("serviceAccountName") == PUBLISHER or any(
            container.get("name") == "publish-certificate"
            or "publish-certificate" in container.get("command", []) + container.get("args", [])
            for container in spec.get("containers", []))

    def check_job_spec(self, spec, *, first_use, running_pod=False):
        a = self.args
        require(spec.get("serviceAccountName") == PUBLISHER and spec.get("restartPolicy") == "Never"
                and not spec.get("initContainers") and len(spec["containers"]) == 1,
                "Unexpected certificate publisher Pod specification.")
        container = spec["containers"][0]
        command = container.get("command", []) + container.get("args", [])
        expected = COMMAND + (["--first-use"] if first_use else [])
        require(container["name"] == "publish-certificate" and container["image"] == a.server_image
                and command == expected and container.get("imagePullPolicy") == "Always" and not container.get("envFrom"),
                "Unexpected publication command or candidate image.")
        env = unique_fields([(entry["name"], entry.get("value")) for entry in container["env"]])
        expected_env = {"TROVE_ENVIRONMENT": a.environment, "TROVE_TLS_HOSTNAME": a.hostname,
                        "TROVE_TLS_SECRET_ARN": a.arn, "TROVE_TLS_ACTIVE_GENERATION": a.generation, "AWS_REGION": a.region}
        if running_pod:
            expected_env.update(AWS_ROLE_ARN=self.site["publisher_role_arn"],
                                AWS_WEB_IDENTITY_TOKEN_FILE="/var/run/secrets/eks.amazonaws.com/serviceaccount/token")
            for name, expected in (("AWS_DEFAULT_REGION", a.region), ("AWS_STS_REGIONAL_ENDPOINTS", "regional")):
                if name in env:
                    expected_env[name] = expected
        require(env == expected_env, "Unexpected publisher environment or generation.")

    def check_publication(self):
        a = self.args
        crons = self.kube("get", "cronjobs", "-n", "trove")["items"]
        matching = [cron for cron in crons if cron["metadata"]["name"] == PUBLISHER
                    or self.publisher_pod(cron["spec"]["jobTemplate"]["spec"]["template"]["spec"])]
        require(len(matching) <= 1 and (not matching or matching[0]["metadata"]["name"] == PUBLISHER),
                "Unexpected certificate publisher schedule.")
        cron = matching[0] if matching else None
        jobs = self.kube("get", "jobs", "-n", "trove")["items"]
        pods = self.kube("get", "pods", "-n", "trove")["items"]
        evidence = {}
        if cron is not None:
            require(cron["spec"]["suspend"] is True and not cron.get("status", {}).get("active"),
                    "Suspend scheduled publication and wait for active Jobs.")
            meta = cron["metadata"]
            require(re.fullmatch(UID, meta["uid"]) and re.fullmatch("[0-9]+", meta["resourceVersion"]),
                    "Unexpected publisher schedule identity.")
            evidence.update(cron_uid=meta["uid"], cron_resource_version=meta["resourceVersion"])
        publisher_jobs = [job for job in jobs if self.publisher_pod(job["spec"]["template"]["spec"])
                          or any(ref.get("kind") == "CronJob" and ref.get("name") == PUBLISHER
                                 for ref in job["metadata"].get("ownerReferences", []))]
        job_uids = {job["metadata"]["uid"] for job in publisher_jobs}
        publisher_pods = [pod for pod in pods if self.publisher_pod(pod["spec"])
                          or any(ref["uid"] in job_uids for ref in pod["metadata"].get("ownerReferences", []))]
        if not a.first_use_job:
            require(not publisher_jobs and not publisher_pods, "Reconcile previous publication attempts before bootstrap.")
        else:
            require(cron is not None, "Missing suspended publisher schedule.")
            self.check_job_spec(cron["spec"]["jobTemplate"]["spec"]["template"]["spec"], first_use=False)
            require(len(publisher_jobs) == len(publisher_pods) == 1,
                    "Expected exactly one publisher Job and one publisher Pod.")
            job = publisher_jobs[0]
            meta, status = job["metadata"], job["status"]
            spec = job["spec"]
            require(meta["name"] == a.first_use_job and meta["uid"] == a.first_use_job_uid
                    and re.fullmatch("[0-9]+", meta["resourceVersion"])
                    and not meta.get("deletionTimestamp") and not meta.get("ownerReferences")
                    and spec.get("parallelism", 1) == spec.get("completions", 1) == 1
                    and not status.get("active") and not status.get("terminating")
                    and status.get("succeeded") == 1 and not status.get("failed")
                    and not any(status.get("uncountedTerminatedPods", {}).values())
                    and not any(c["type"] in ("Failed", "FailureTarget") and c["status"] == "True" for c in status["conditions"])
                    and any(c["type"] == "Complete" and c["status"] == "True" for c in status["conditions"]),
                    "Authorized first-use Job did not complete successfully.")
            self.check_job_spec(job["spec"]["template"]["spec"], first_use=True)
            pod = publisher_pods[0]
            owners = pod["metadata"].get("ownerReferences", [])
            require(len(owners) == 1 and owners[0]["uid"] == a.first_use_job_uid and owners[0].get("controller") is True
                    and owners[0].get("kind") == "Job" and owners[0].get("name") == a.first_use_job,
                    "Unexpected first-use Pod owner.")
            self.check_job_spec(pod["spec"], first_use=True, running_pod=True)
            node_name = pod["spec"]["nodeName"]
            require(re.fullmatch(r"[a-z0-9][a-z0-9.-]{0,252}", node_name), "Unexpected publisher node name.")
            node = self.kube("get", "node", node_name)
            require(node["metadata"]["name"] == node_name and re.fullmatch(UID, node["metadata"]["uid"])
                    and node["metadata"]["labels"]["kubernetes.io/os"] == "linux"
                    and node["metadata"]["labels"]["kubernetes.io/arch"] == "amd64"
                    and node["status"]["nodeInfo"]["operatingSystem"] == "linux"
                    and node["status"]["nodeInfo"]["architecture"] == "amd64", "Publisher ran on an unexpected platform.")
            status = pod["status"]
            containers = status["containerStatuses"]
            image_digest = self.image_identities.get(containers[0]["imageID"]) if len(containers) == 1 else None
            require(status["phase"] == "Succeeded" and len(containers) == 1
                    and containers[0]["name"] == "publish-certificate"
                    and containers[0].get("restartCount") == 0 and not containers[0].get("lastState")
                    and image_digest
                    and containers[0]["state"]["terminated"]["exitCode"] == 0
                    and re.fullmatch(UID, pod["metadata"]["uid"])
                    and not pod["metadata"].get("deletionTimestamp")
                    and re.fullmatch("[0-9]+", pod["metadata"]["resourceVersion"]), "First-use publisher Pod did not succeed.")
            evidence.update(job_uid=meta["uid"], job_resource_version=meta["resourceVersion"],
                            pod_uid=pod["metadata"]["uid"], pod_resource_version=pod["metadata"]["resourceVersion"],
                            pod_image_digest=image_digest, node_uid=node["metadata"]["uid"], node_platform=a.server_platform)
        return evidence

    @staticmethod
    def identity(item, kind, name):
        meta = item["metadata"]
        require(item["apiVersion"] == "v1" and item["kind"] == kind and meta["name"] == name
                and meta.get("namespace") == ("trove" if kind == "Secret" else None)
                and re.fullmatch(UID, meta["uid"]) and re.fullmatch("[0-9]+", meta["resourceVersion"])
                and "deletionTimestamp" not in meta, "Unexpected Kubernetes identity.")
        return {"uid": meta["uid"], "resource_version": meta["resourceVersion"]}

    def annotations(self, name):
        annotations = ISSUER.copy() if name == ISSUED else {GENERATION: self.args.generation}
        if name == SERVING and not self.args.first_use:
            annotations[VERSION] = self.args.version
        return annotations

    def target(self, item, name, *, allow_legacy=False):
        result = self.identity(item, "Secret", name)
        meta = item["metadata"]
        require(item["type"] == "kubernetes.io/tls" and item.get("immutable", False) is False and not meta.get("ownerReferences")
                and item["data"] == self.data, "TLS target is managed, immutable or differs from the approved pair.")
        annotations = meta.get("annotations", {})
        expected = self.annotations(name)
        if name == SERVING and allow_legacy and not self.args.first_use and ISSUER.items() <= annotations.items():
            require(GENERATION not in annotations and VERSION not in annotations, "Conflicting legacy registration.")
            result["legacy"] = True
        else:
            require(expected.items() <= annotations.items() and (VERSION in annotations) == (VERSION in expected)
                    and (GENERATION in annotations) == (GENERATION in expected)
                    and (name != SERVING or not ISSUER.keys() & annotations.keys()), "Unexpected TLS annotations.")
        return result

    def cluster_uid(self):
        system = self.identity(self.kube("get", "namespace", "kube-system"), "Namespace", "kube-system")
        require(system["uid"] == self.args.cluster_uid, "The kube-system UID differs from the independent record.")

    def inspect(self):
        a = self.args
        self.operator()
        self.check_bucket()
        if a.end_registration:
            return self.inspect_former_registration()
        if a.create_store:
            found = self.aws("secretsmanager", "list-secrets", "--include-planned-deletion", "--filters", "Key=name,Values=" + NAME)
            require(not found.get("NextToken") and all(item["Name"] != NAME for item in found["SecretList"]),
                    "Store already exists. Reconcile its exact ARN independently.")
            return dict(self.site, create_store=NAME)
        config = self.connect()
        self.cluster_uid()
        self.check_publisher_identity()
        registration, history, intent = self.retained(a.arn)
        self.check_writers(bool(registration) and intent.startswith(("registered:", "ready:")))
        namespace = self.kube("get", "namespace", "trove", "--ignore-not-found")
        state = dict(self.site, config_sha256=config, history_sha256=history, registration=registration, intent=intent,
                     namespace=self.identity(namespace, "Namespace", "trove")["uid"] if namespace is not None else None)
        allow_legacy = not registration and (intent is None or intent.startswith("legacy:"))
        for name in (ISSUED, SERVING):
            item = self.kube("get", "secret", name, "-n", "trove", "--ignore-not-found")
            require(item is None or namespace, "Missing target namespace.")
            state[name] = self.target(item, name, allow_legacy=allow_legacy) if item is not None else None
        issued, serving = state[ISSUED], state[SERVING]
        if registration:
            require(issued and serving and registration["ServingSecretUID"] == serving["uid"],
                    "Registered TLS target missing or replaced. Independent recovery required.")
        if not registration and intent is None:
            # The presence of a generation-annotated target without its
            # independent registration is never evidence of a new bootstrap.
            require(not serving or serving.get("legacy"), "Unregistered serving target requires independent recovery.")
            require(not state[ISSUED], "Unregistered issuance target requires independent recovery.")
            if a.first_use:
                pending = "empty:" + self.seed
            elif serving:
                pending = "legacy:" + serving["uid"] + ":" + self.seed
            else:
                require(a.retained_authorization, "Populated unregistered store requires separately reviewed retained authorization.")
                pending = "retained:" + self.seed
            state["intent_pending"] = pending
        elif intent and not intent.startswith("registered:"):
            state["intent_pending"] = intent
            if intent.startswith("legacy:"):
                require(serving and serving["uid"] == intent.split(":")[1], "Legacy serving target was replaced.")
        if state.get("intent_pending") or a.first_use or a.first_use_job:
            state["publication"] = self.check_publication()
        if a.first_use_job and (registration["ServingBootstrap"] == "empty" or intent.startswith("ready:")):
            pending = "ready:" + digest([self.site, history, issued, serving, state["publication"]])
            require(not intent.startswith("ready:") or intent == pending,
                    "First-use publication proof or target changed before confirmation.")
            require(intent.startswith(("registered:", "ready:")), "Expected the original empty registration or pending readiness.")
            state["intent_pending"] = pending
        if state.get("intent_pending", "").startswith(("empty:", "legacy:", "retained:")):
            state["legacy_disarm"] = self.check_legacy_disarm()
        self.cluster_uid()
        self.check_publisher_identity()
        require(self.retained(a.arn) == (registration, history, intent), "Store changed during target verification.")
        return state

    def check_former_runtime(self):
        """No cluster or publisher role is left, and the store admits only the provisioning role.

        The policy is evaluated for every request, so it also stops sessions
        that the former publisher role was issued.
        """
        a = self.args
        clusters = self.aws("eks", "list-clusters")
        roles = self.aws("iam", "list-roles")
        require(isinstance(clusters["clusters"], list) and not clusters.get("nextToken") and self.cluster not in clusters["clusters"],
                "The former cluster still exists. Remove the runtime first.")
        require(isinstance(roles["Roles"], list) and roles["Roles"] and not roles.get("IsTruncated")
                and not any(role["RoleName"].startswith(self.cluster + "-certpub-") for role in roles["Roles"]),
                "A certificate publisher role still exists. Remove the runtime first.")
        try:
            verify_retained_policy(self.aws, arn=a.arn, environment=a.environment, role_id=None)
        except (ValueError, KeyError, TypeError):
            raise Refused("The certificate store is not closed.") from None

    def inspect_former_registration(self):
        a, names = self.args, REGISTRATION | {INTENT}
        self.check_former_runtime()
        info, values = self.store_tags(a.arn)
        remaining = {name: value for name, value in values.items() if name in names}
        require(values == self.base | remaining, "Incorrect certificate store tags.")
        record = None
        if self.record.exists():
            record = json.loads(self.record.read_bytes(), object_pairs_hook=unique_fields)
        registration = remaining if record is None else record.get("registration")
        check_ended_registration(registration, a.generation)
        require(remaining.items() <= registration.items(), "The store has another registration than the record.")
        history, _ = self.version_history(a.arn, info)
        require(self.store.read(self, a.version).fingerprint == a.fingerprint, "Unexpected certificate fingerprint.")
        self.former = dict(self.site, history_sha256=digest(history), registration=registration)
        require(record in (None, self.former), "The record belongs to another registration or certificate history.")
        self.check_former_runtime()
        return dict(self.former, record=str(self.record), recorded=record is not None, remaining=remaining)

    def end_registration(self, state):
        if not state["recorded"]:
            self.confirm_lock()
            save_new(self.record, self.former)
            state["recorded"] = True
        require(self.inspect() == state, "The former registration changed after it was saved.")
        if state["remaining"]:
            self.confirm_lock()
            self.aws("secretsmanager", "untag-resource", "--secret-id", self.args.arn, "--tag-keys", *sorted(state["remaining"]))
            state["remaining"] = {}
            require(self.inspect() == state, "The end of the registration was not confirmed.")
        return state

    def apply(self, state):
        a = self.args
        if a.end_registration:
            return self.end_registration(state)
        if a.create_store:
            self.confirm_lock()
            receipt = self.aws("secretsmanager", "create-secret", "--name", NAME, "--tags", tags(self.base))
            arn = self.check_store(receipt["ARN"]).arn
            require(receipt["Name"] == NAME and "VersionId" not in receipt, "Unexpected store creation receipt.")
            self.retained(arn)
            return dict(self.site, arn=arn)
        if state.get("intent_pending") and state["intent"] != state["intent_pending"]:
            self.confirm_lock()
            self.pending = state["intent_pending"]
            self.aws("secretsmanager", "tag-resource", "--secret-id", a.arn,
                     "--tags", tags({INTENT: state["intent_pending"]}))
            state["intent"] = state["intent_pending"]
            require(self.inspect() == state, "Bootstrap intent readback failed.")
        if not state["namespace"]:
            self.confirm_lock()
            item = self.kube("create", "-f", "-", body={"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": "trove"}})
            state["namespace"] = self.identity(item, "Namespace", "trove")["uid"]
        for name in (ISSUED, SERVING):
            before = state[name]
            if before and not before.get("legacy"):
                continue
            require(self.inspect() == state, "Bootstrap changed before seeding. Plan again.")
            self.confirm_lock()
            if before:
                # Migrate only matching legacy metadata. Never write over existing TLS data.
                patch = {"metadata": {"uid": before["uid"], "resourceVersion": before["resource_version"],
                                      "annotations": {**dict.fromkeys(ISSUER), **self.annotations(name)}}}
                item = self.kube("patch", "secret", name, "-n", "trove", "--type=merge", "--patch-file=/dev/stdin", body=patch)
            else:
                item = self.kube("create", "-n", "trove", "-f", "-", body={
                    "apiVersion": "v1", "kind": "Secret", "type": "kubernetes.io/tls", "data": self.data,
                    "metadata": {"name": name, "namespace": "trove", "annotations": self.annotations(name)}})
            state[name] = self.target(item, name)
            require(not before or state[name]["uid"] == before["uid"], "Legacy target changed.")
        legacy_disarm = state.get("legacy_disarm")
        if legacy_disarm is not None:
            require(self.check_legacy_disarm() == legacy_disarm, "Legacy controller disarm changed.")
        require(self.inspect() == state, "Target readback changed. Plan again.")
        desired = dict(ActiveGeneration=a.generation, ClusterUID=a.cluster_uid, ServingSecretUID=state[SERVING]["uid"],
                       ServingBootstrap="empty" if a.first_use else "ready")
        if state["registration"] != desired:
            changes = {"ServingBootstrap": "ready"} if state["registration"] else desired
            if legacy_disarm is not None:
                require(self.check_legacy_disarm() == legacy_disarm, "Legacy controller disarm changed.")
            if "publication" in state:
                require(self.check_publication() == state["publication"], "Publication evidence changed before registration.")
            self.confirm_lock()
            self.aws("secretsmanager", "tag-resource", "--secret-id", a.arn, "--tags", tags(changes))
            state["registration"] = desired
            if desired["ServingBootstrap"] == "ready" and not a.first_use_job and not state.get("intent_pending"):
                state.pop("publication", None)
            require(self.inspect() == state, "Registration readback failed. Reconcile before enabling consumers.")
        if state.get("intent_pending"):
            require(self.inspect() == state, "Pending bootstrap changed before confirmation.")
            self.confirm_lock()
            confirmed = confirmed_registration_intent(desired)
            self.aws("secretsmanager", "tag-resource", "--secret-id", a.arn,
                     "--tags", tags({INTENT: confirmed}))
            state["intent"] = confirmed
            state.pop("intent_pending")
            state.pop("legacy_disarm", None)
            if desired["ServingBootstrap"] == "ready" and not a.first_use_job:
                state.pop("publication", None)
            require(self.inspect() == state, "Confirmed bootstrap intent changed. Reconcile before enabling consumers.")
        return state


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("action", choices=("plan", "apply"))
    for name in ("environment", "account", "region", "hostname"):
        parser.add_argument("--" + name, required=True)
    parser.add_argument("--create-store", action="store_true")
    parser.add_argument("--arn")
    parser.add_argument("--generation")
    parser.add_argument("--publisher-role-id", help="Independently pinned immutable role ID from infrastructure outputs.")
    parser.add_argument("--cluster-uid")
    parser.add_argument("--kubeconfig", type=Path)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--first-use", action="store_true")
    source.add_argument("--version")
    parser.add_argument("--fingerprint", help="Independently recorded lowercase leaf SHA-256.")
    parser.add_argument("--trust-roots", type=Path)
    parser.add_argument("--first-use-job")
    parser.add_argument("--first-use-job-uid")
    parser.add_argument("--server-image")
    parser.add_argument("--candidate", type=Path, help="Verified candidate.json from the publication artifact.")
    parser.add_argument("--candidate-sha256", help="Independently approved SHA-256 of candidate.json.")
    parser.add_argument("--server-platform", choices=("linux/amd64",))
    parser.add_argument("--server-platform-record", type=Path, help="server-amd64.json from the same verified publication artifact.")
    parser.add_argument("--server-platform-record-sha256", help="Independently approved SHA-256 of the platform record.")
    parser.add_argument("--server-runtime-manifest", type=Path, help="Exact raw manifest bytes if the runtime reports a config digest.")
    parser.add_argument("--retained-authorization", type=Path, help="Independently reviewed JSON authorizing this exact retained import.")
    parser.add_argument("--retained-authorization-sha256", help="Approved SHA-256 of the retained import authorization.")
    parser.add_argument("--end-registration", action="store_true",
                        help="End the registration of a removed runtime. Pass its --generation and a --record path.")
    parser.add_argument("--record", type=Path, help="New private file for the former registration, outside the repository.")
    parser.add_argument("--resume-intent", help="Exact pending BootstrapIntent after independent reconciliation.")
    parser.add_argument("--approve")
    args = parser.parse_args(argv)
    try:
        require((args.action == "plan" and args.approve is None) or
                (args.action == "apply" and re.fullmatch("[0-9a-f]{64}", args.approve or "")), "Apply requires --approve HASH.")
        bootstrap = Bootstrap(args)
        state = bootstrap.inspect()
        require(args.resume_intent is None or args.resume_intent == state.get("intent_pending") == state.get("intent"),
                "Resume requires the exact pending intent.")
        changes = actions(state)
        approval = digest(dict(state, actions=changes))
        if args.action == "apply":
            require(args.approve == approval, "Approved bootstrap changed. Plan again.")
            try:
                bootstrap.acquire()
                require(bootstrap.inspect() == state, "Approved bootstrap changed after acquiring the lock.")
                state = bootstrap.apply(state)
                bootstrap.release()
            except Refused as error:
                raise Refused(f"{error} Reconcile the registration lock before any retry.") from None
            except Exception:
                raise Refused("TLS apply was not confirmed. Reconcile the registration lock and state before retrying.") from None
        print(json.dumps(dict(state, actions=changes, plan_sha256=approval), sort_keys=True))
    except Refused as error:
        sys.exit(f"Refused: {error}")
    except Exception:
        sys.exit("Refused: TLS bootstrap could not be verified. Reconcile the store and cluster before retrying.")


if __name__ == "__main__":
    main()
