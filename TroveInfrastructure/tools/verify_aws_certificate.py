# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Check the serving Secret against an independently recorded current certificate version."""

import argparse
import base64
import json
import os
from pathlib import Path
import re
import sys

from cryptography import x509
from cryptography.x509.verification import Store

from aws_certificate import (CertificateStore, GENERATION, INTENT, ISSUED, ISSUER, REGISTRATION, Refused, SERVING, UID,
                             VERSION, confirmed_registration_intent, require, unique_fields)
from certificate_publisher_identity import ROLE_ID_PATTERN, issuer_name, verify_identity, verify_retained_policy
import repeated_reads


def read(command, message):
    try:
        result = repeated_reads.repeat(command, lambda: repeated_reads.limited(command, timeout=30))
    except repeated_reads.Unanswered as error:
        raise Refused(str(error)) from None
    require(result.returncode == 0, message)
    return json.loads(result.stdout)


class Reader:
    def __init__(self, store):
        # The provisioning role and the retained certificate outlive the cluster
        # and deployment secrets. Check the caller before reading either pair.
        self.region, account = store.arn.split(":")[3:5]
        require(os.environ.get("TROVE_ENVIRONMENT") == store.environment
                and os.environ.get("AWS_REGION") == self.region, "Unexpected operator environment or region.")
        caller = self._read("sts", "get-caller-identity")
        role = f"arn:aws:sts::{account}:assumed-role/trove-{store.environment}-deployer/"
        require(caller["Account"] == account and re.fullmatch(role + r"[\w+=,.@-]+", caller["Arn"]),
                "Unexpected provisioning role.")
        self.store = store
        self.registration = self.read_registration()

    def read_registration(self):
        store = self.store
        metadata = self._read("secretsmanager", "describe-secret", "--secret-id", store.arn)
        require(metadata.get("ARN") == store.arn and not metadata.get("DeletedDate")
                and metadata.get("RotationEnabled", False) is False, "Unexpected certificate store.")
        tags = metadata.get("Tags") or []
        for key, expected in (("Environment", store.environment), ("Hostname", store.hostname),
                              ("managed-by", "external-secrets")):
            values = [tag.get("Value") for tag in tags if tag.get("Key") == key]
            require(values == [expected], f"Missing, duplicate or incorrect certificate store {key} tag.")
        values = unique_fields([(tag["Key"], tag["Value"]) for tag in tags])
        registration = {key: values[key] for key in REGISTRATION if key in values}
        expected_tags = {"Environment", "Hostname", "managed-by"}
        if registration:
            expected_tags |= REGISTRATION | {INTENT}
        require(values.keys() == expected_tags, "Unexpected certificate store registration tags.")
        require(not registration or registration.keys() == REGISTRATION, "Incomplete certificate store registration.")
        if registration or INTENT in values:
            require(registration and values.get(INTENT) == confirmed_registration_intent(registration),
                    "Certificate store registration is incomplete or lost. Independent recovery required.")
        return registration

    def _read(self, *arguments):
        return read(["aws", "--region", self.region, "--output", "json", *arguments], "Operator read failed.")

    def get_secret_value(self, *, SecretId, VersionId, VersionStage):
        return self._read("secretsmanager", "get-secret-value", "--secret-id", SecretId,
                          "--version-id", VersionId, "--version-stage", VersionStage)


def cluster_get(kind, name):
    namespace = [] if kind == "namespace" else ["-n", "trove"]
    return read(["kubectl", "get", kind, name, *namespace, "-o", "json"], "Cluster read failed.")


def serving_identity(secret, registration, version, *, legacy):
    metadata = secret["metadata"]
    require(secret.get("kind") == "Secret" and secret.get("apiVersion") == "v1"
            and metadata.get("name") == SERVING and metadata.get("namespace") == "trove"
            and re.fullmatch(UID, metadata.get("uid", "")) and re.fullmatch("[0-9]+", metadata.get("resourceVersion", ""))
            and not metadata.get("deletionTimestamp") and secret["type"] == "kubernetes.io/tls"
            and set(secret["data"]) == {"tls.crt", "tls.key"}, "Unexpected serving Secret identity.")
    annotations = metadata.get("annotations", {})
    if legacy:
        require(GENERATION not in annotations and VERSION not in annotations,
                "Generation-annotated target requires independent registration recovery.")
    else:
        require(metadata["uid"] == registration["ServingSecretUID"]
                and annotations.get(GENERATION) == registration["ActiveGeneration"]
                and annotations.get(VERSION) == version
                and not ISSUER.keys() & annotations.keys(), "Serving Secret does not match the registered generation and version.")
    return metadata["uid"], metadata["resourceVersion"]


def cluster_uid():
    namespace = cluster_get("namespace", "kube-system")
    metadata = namespace["metadata"]
    require(namespace.get("apiVersion") == "v1" and namespace.get("kind") == "Namespace"
            and metadata.get("name") == "kube-system" and not metadata.get("deletionTimestamp")
            and re.fullmatch(UID, metadata.get("uid", "")), "Unexpected Kubernetes cluster identity.")
    return metadata["uid"]


def verify_publisher(reader, store, registration, role_id):
    require(re.fullmatch(ROLE_ID_PATTERN, role_id or ""), "Pin the immutable generation-specific publisher role ID.")
    region, account = store.arn.split(":")[3:5]
    cluster_name = f"trove-{store.environment}"
    cluster = reader._read("eks", "describe-cluster", "--name", cluster_name)["cluster"]
    require(cluster.get("arn") == f"arn:aws:eks:{region}:{account}:cluster/{cluster_name}"
            and cluster.get("name") == cluster_name and cluster.get("status") == "ACTIVE",
            "Unexpected publisher EKS cluster.")
    try:
        issuer = issuer_name(region, cluster["identity"]["oidc"]["issuer"])
        verify_identity(reader._read, arn=store.arn, environment=store.environment, hostname=store.hostname,
                        generation=registration["ActiveGeneration"], issuer=issuer, role_id=role_id)
        verify_retained_policy(reader._read, arn=store.arn, environment=store.environment, role_id=role_id)
    except (KeyError, TypeError, ValueError):
        raise Refused("The generation-specific publisher identity or retained store fence differs.") from None


def verify(store, version, *, stored_only=False, legacy_migration=False, cluster_uid_pin=None, publisher_role_id=None):
    reader = Reader(store)
    if stored_only:
        require(not legacy_migration and cluster_uid_pin is None and publisher_role_id is None, "Stored-only verification has no cluster target.")
        return store.read(reader, version).fingerprint
    registration = reader.registration
    if legacy_migration:
        require(not registration and publisher_role_id is None, "Legacy migration requires an unregistered certificate store.")
        require(cluster_uid_pin and re.fullmatch(UID, cluster_uid_pin),
                "Legacy migration requires an independently recorded cluster UID.")
    else:
        require(registration and registration["ServingBootstrap"] == "ready"
                and re.fullmatch("[A-Za-z0-9][A-Za-z0-9_-]{0,63}", registration["ActiveGeneration"])
                and registration["ActiveGeneration"].lower() != "disabled"
                and re.fullmatch(UID, registration["ClusterUID"]) and re.fullmatch(UID, registration["ServingSecretUID"]),
                "Expected a ready certificate store registration.")
        require(cluster_uid_pin is None or cluster_uid_pin == registration["ClusterUID"], "Unexpected registered cluster UID.")
        cluster_uid_pin = registration["ClusterUID"]
    require(cluster_uid() == cluster_uid_pin, "Unexpected Kubernetes cluster UID.")
    if not legacy_migration:
        verify_publisher(reader, store, registration, publisher_role_id)
    certificate = cluster_get("certificate", "trove-main-tls-cert")
    spec = certificate["spec"]
    require(spec["issuerRef"].get("group") == "cert-manager.io"
            and spec["issuerRef"]["name"] == "letsencrypt-prod" and spec["issuerRef"]["kind"] == "ClusterIssuer"
            and spec["dnsNames"] == [store.hostname] and spec["secretName"] == (SERVING if legacy_migration else ISSUED),
            "Unexpected deployment, issuer or serving target.")
    secret = cluster_get("secret", SERVING)
    identity = serving_identity(secret, registration, version, legacy=legacy_migration)
    serving = store.validate({name: base64.b64decode(secret["data"][name], validate=True).decode("ascii")
                              for name in ("tls.crt", "tls.key")})
    current = store.read(reader, version)
    require(current == serving, "Stored and serving certificates differ.")
    # Detect an update during verification without reporting either Secret.
    require(serving_identity(cluster_get("secret", SERVING), registration, version, legacy=legacy_migration) == identity,
            "Serving Secret changed during verification.")
    require(cluster_get("certificate", "trove-main-tls-cert")["spec"] == spec, "Certificate target changed during verification.")
    require(cluster_uid() == cluster_uid_pin, "Cluster changed during verification.")
    require(reader.read_registration() == registration and store.read(reader, version) == current,
            "Certificate store changed during verification.")
    if not legacy_migration:
        verify_publisher(reader, store, registration, publisher_role_id)
    return current.fingerprint


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--environment", required=True, help="Expected deployment environment.")
    parser.add_argument("--arn", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--hostname", required=True)
    parser.add_argument("--trust-roots", type=Path, required=True, help="Approved public issuer roots in PEM format.")
    scope = parser.add_mutually_exclusive_group()
    scope.add_argument("--stored-only", action="store_true", help="Validate the pinned version before a cluster rebuild.")
    scope.add_argument("--legacy-migration", action="store_true", help="Verify an unregistered legacy serving target before migration.")
    parser.add_argument("--cluster-uid", help="Independently recorded kube-system UID (required for legacy migration).")
    parser.add_argument("--publisher-role-id", help="Independently pinned IAM role ID for registered verification.")
    args = parser.parse_args()
    try:
        roots = Store(x509.load_pem_x509_certificates(args.trust_roots.read_bytes()))
        store = CertificateStore(args.arn, args.hostname, roots, args.environment)
        fingerprint = verify(store, args.version, stored_only=args.stored_only, legacy_migration=args.legacy_migration,
                             cluster_uid_pin=args.cluster_uid, publisher_role_id=args.publisher_role_id)
    except Refused as error:
        sys.exit(f"Refused: {error}")
    except Exception:
        sys.exit("Refused: Could not verify the certificate. Check operator access, trust roots and deployment state.")
    scope = "Stored certificate" if args.stored_only else "Matching stored and serving certificates"
    print(f"{scope}, version {args.version}, leaf SHA-256 {fingerprint}")


if __name__ == "__main__":
    main()
