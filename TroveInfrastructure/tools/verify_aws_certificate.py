# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Check the serving Secret against an independently recorded current certificate version."""

import argparse
import base64
import json
import os
from pathlib import Path
import subprocess
import sys

from cryptography import x509
from cryptography.x509.verification import Store

from aws_certificate import CertificateStore, Refused, require


class Reader:
    def __init__(self, store):
        # The provisioning role and the retained certificate outlive the cluster
        # and deployment secrets. Check the caller before reading either pair.
        self.region, account = store.arn.split(":")[3:5]
        require(os.environ.get("TROVE_ENVIRONMENT") == store.environment
                and os.environ.get("AWS_REGION") == self.region, "Unexpected operator environment or region.")
        caller = self._read("sts", "get-caller-identity")
        role = f"arn:aws:sts::{account}:assumed-role/trove-{store.environment}-deployer/"
        require(caller["Account"] == account and caller["Arn"].startswith(role), "Unexpected provisioning role.")
        metadata = self._read("secretsmanager", "describe-secret", "--secret-id", store.arn)
        require(metadata.get("ARN") == store.arn and not metadata.get("DeletedDate"), "Unexpected certificate store.")
        tags = metadata.get("Tags") or []
        for key, expected in (("Environment", store.environment), ("managed-by", "external-secrets")):
            values = [tag.get("Value") for tag in tags if tag.get("Key") == key]
            require(values == [expected], f"Missing, duplicate or incorrect certificate store {key} tag.")

    def _read(self, *arguments):
        result = subprocess.run(["aws", "--region", self.region, "--output", "json", *arguments],
                                capture_output=True, timeout=30, check=False)
        require(result.returncode == 0, "Operator read failed.")
        return json.loads(result.stdout)

    def get_secret_value(self, *, SecretId, VersionId, VersionStage):
        return self._read("secretsmanager", "get-secret-value", "--secret-id", SecretId,
                          "--version-id", VersionId, "--version-stage", VersionStage)


def cluster_get(kind, name):
    result = subprocess.run(["kubectl", "get", kind, name, "-n", "trove", "-o", "json"],
                            capture_output=True, timeout=30, check=False)
    require(result.returncode == 0, "Cluster read failed.")
    return json.loads(result.stdout)


def verify(store, version, *, stored_only=False):
    reader = Reader(store)
    if stored_only:
        return store.read(reader, version).fingerprint
    certificate = cluster_get("certificate", "trove-main-tls-cert")
    spec = certificate["spec"]
    require(spec["issuerRef"].get("group") == "cert-manager.io"
            and spec["issuerRef"]["name"] == "letsencrypt-prod" and spec["issuerRef"]["kind"] == "ClusterIssuer"
            and spec["dnsNames"] == [store.hostname] and spec["secretName"] == "trove-main-tls-secret",
            "Unexpected deployment, issuer or serving target.")
    secret = cluster_get("secret", spec["secretName"])
    require(secret["type"] == "kubernetes.io/tls", "Unexpected serving Secret type.")
    serving = store.validate({name: base64.b64decode(secret["data"][name], validate=True).decode("ascii")
                              for name in ("tls.crt", "tls.key")})
    current = store.read(reader, version)
    require(current == serving, "Stored and serving certificates differ.")
    # Detect an update during verification without reporting either Secret.
    require(cluster_get("secret", spec["secretName"])["metadata"]["resourceVersion"] == secret["metadata"]["resourceVersion"],
            "Serving Secret changed during verification.")
    return current.fingerprint


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--environment", required=True, help="Expected deployment environment.")
    parser.add_argument("--arn", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--hostname", required=True)
    parser.add_argument("--trust-roots", type=Path, required=True, help="Approved public issuer roots in PEM format.")
    parser.add_argument("--stored-only", action="store_true", help="Validate the pinned version before a cluster rebuild.")
    args = parser.parse_args()
    try:
        roots = Store(x509.load_pem_x509_certificates(args.trust_roots.read_bytes()))
        store = CertificateStore(args.arn, args.hostname, roots, args.environment)
        fingerprint = verify(store, args.version, stored_only=args.stored_only)
    except Refused as error:
        sys.exit(str(error))
    except Exception:
        sys.exit("Could not verify the certificate. Check operator access, trust roots and deployment state.")
    scope = "Stored certificate" if args.stored_only else "Matching stored and serving certificates"
    print(f"{scope}, version {args.version}, leaf SHA-256 {fingerprint}")


if __name__ == "__main__":
    main()
