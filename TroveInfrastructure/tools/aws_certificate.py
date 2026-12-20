# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Validate a pinned Secrets Manager certificate version and fence a renewal against it.

The caller supplies the environment's trusted ARN, version and trust anchors independently
of the material being checked. No credentials, filesystem or cluster access in this module.
"""

from dataclasses import dataclass, field
from datetime import datetime, timezone
import base64
import json
import re
import uuid

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.x509.oid import ExtendedKeyUsageOID
from cryptography.x509.verification import PolicyBuilder, Store


ISSUED = "trove-main-tls-issued"
SERVING = "trove-main-tls-secret"
GENERATION = "trove.schmiedmayerlab.org/tls-generation"
VERSION = "trove.schmiedmayerlab.org/tls-version"
ISSUER = {"cert-manager.io/certificate-name": "trove-main-tls-cert", "cert-manager.io/issuer-name": "letsencrypt-prod",
          "cert-manager.io/issuer-kind": "ClusterIssuer", "cert-manager.io/issuer-group": "cert-manager.io"}
UID = r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}"
REGISTRATION = {"ActiveGeneration", "ClusterUID", "ServingSecretUID", "ServingBootstrap"}
INTENT = "BootstrapIntent"


def confirmed_registration_intent(registration):
    require(registration["ServingBootstrap"] in ("empty", "ready"), "Invalid registration bootstrap state.")
    return ":".join(("registered", registration["ActiveGeneration"], registration["ClusterUID"],
                     registration["ServingSecretUID"], registration["ServingBootstrap"]))


class Refused(Exception):
    """Safe to report without the SDK response or certificate material."""


def require(condition, message):
    if not condition:
        raise Refused(message)


def unique_fields(items):
    require(len(dict(items)) == len(items), "Duplicate certificate field.")
    return dict(items)


def normalized_pem(value):
    require(isinstance(value, str) and len(value.encode("ascii")) <= 65_536, "Invalid PEM size.")
    return value.replace("\r\n", "\n").strip("\r\n")


def optional_extension(certificate, kind):
    try:
        return certificate.extensions.get_extension_for_class(kind).value
    except x509.ExtensionNotFound:
        return None


def verify_key_pem(pem):
    document = re.fullmatch(r"-----BEGIN ((?:EC |RSA )?PRIVATE KEY)-----\n([A-Za-z0-9+/=\n]+)\n-----END \1-----", pem)
    require(document is not None, "Invalid private key PEM.")
    encoded = document[2].replace("\n", "")
    canonical = base64.b64encode(base64.b64decode(encoded, validate=True)).decode()
    require(document[2] == "\n".join(canonical[i:i + 64] for i in range(0, len(canonical), 64)),
            "Invalid private key PEM.")


@dataclass(frozen=True)
class Pair:
    chain: str = field(repr=False)
    key: str = field(repr=False)
    fingerprint: str
    starts: datetime
    expires: datetime


@dataclass(frozen=True)
class CertificateStore:
    arn: str
    hostname: str
    roots: Store
    environment: str

    def __post_init__(self):
        require(re.fullmatch("[a-z][a-z0-9]{1,15}", self.environment), "Invalid deployment environment.")
        require(self.environment != "tlsrehearsal" and not self.hostname.startswith("tlsrehearsal."),
                "The trusted certificate store is unavailable for rehearsals.")
        require(re.fullmatch(r"arn:aws:secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:tls-certificate-[a-zA-Z0-9]{6}",
                             self.arn), "Expected the exact certificate secret ARN.")
        require(re.fullmatch(r"(?:[a-z0-9][a-z0-9-]*\.)+[a-z0-9-]+", self.hostname), "Invalid certificate hostname.")

    def validate(self, fields):
        """Verify exactly one unencrypted key and the ordered server chain in memory."""
        try:
            require(isinstance(fields, dict) and set(fields) == {"tls.crt", "tls.key"}, "Expected a TLS pair.")
            chain, key = fields["tls.crt"], fields["tls.key"]
            chain_pem, key_pem = normalized_pem(chain), normalized_pem(key)
            certificates = x509.load_pem_x509_certificates(chain_pem.encode("ascii"))
            require("\n".join(cert.public_bytes(serialization.Encoding.PEM).decode().rstrip("\n")
                              for cert in certificates) == chain_pem, "Invalid certificate PEM.")
            leaf, *intermediates = certificates
            name = x509.DNSName(self.hostname)
            instant = datetime.now(timezone.utc)
            require(leaf.not_valid_before_utc <= instant < leaf.not_valid_after_utc, "Certificate is outside its validity period.")
            verifier = PolicyBuilder().store(self.roots).time(instant).build_server_verifier(name)
            verified = verifier.verify(leaf, intermediates)
            require(verified[:-1] == [leaf, *intermediates], "Unexpected chain order or extra certificate.")
            names = leaf.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
            require(list(names) == [name], "Expected only the deployment hostname.")
            constraints = leaf.extensions.get_extension_for_class(x509.BasicConstraints).value
            usage = leaf.extensions.get_extension_for_class(x509.KeyUsage).value
            extended = leaf.extensions.get_extension_for_class(x509.ExtendedKeyUsage).value
            require(not constraints.ca and usage.digital_signature and ExtendedKeyUsageOID.SERVER_AUTH in extended,
                    "Expected a server-authentication leaf certificate.")
            for issuer in verified[1:]:
                usage = optional_extension(issuer, x509.KeyUsage)
                extended = optional_extension(issuer, x509.ExtendedKeyUsage)
                require((usage is None or usage.key_cert_sign)
                        and (extended is None or ExtendedKeyUsageOID.SERVER_AUTH in extended), "Invalid certificate issuer usage.")
            verify_key_pem(key_pem)
            private = serialization.load_pem_private_key(key_pem.encode("ascii"), password=None)
            require(private.public_key() == leaf.public_key(), "Certificate and key differ.")
            return Pair(chain, key, leaf.fingerprint(hashes.SHA256()).hex(),
                        leaf.not_valid_before_utc, leaf.not_valid_after_utc)
        except Refused:
            raise
        except Exception:
            raise Refused("Invalid or untrusted TLS identity.") from None

    def read(self, client, version):
        """Require the expected version and label in the same read. Absence never authorizes issuance."""
        return self._read(client, version, "AWSCURRENT")

    def _read(self, client, version, stage):
        require(isinstance(version, str) and re.fullmatch("[a-zA-Z0-9-]{32,64}", version), "Invalid version.")
        try:
            result = client.get_secret_value(SecretId=self.arn, VersionId=version, VersionStage=stage)
            require(result["ARN"] == self.arn and result["VersionId"] == version
                    and isinstance(result["VersionStages"], list) and stage in result["VersionStages"], "Unexpected store or version.")
            return self.validate(json.loads(result["SecretString"], object_pairs_hook=unique_fields))
        except Refused:
            raise
        except Exception:
            raise Refused("Could not verify the stored certificate.") from None

    def promote(self, client, predecessor, issued):
        """Only the active issuer's authenticated candidate may enter here.

        Return material for a guarded serving update only after promotion and readback.
        An uncertain result requires reconciliation against the recorded version.
        """
        before = self.read(client, predecessor)
        candidate = self.validate(issued)
        if candidate == before:
            return predecessor, before
        require(candidate.starts > before.starts and candidate.expires > before.expires,
                "Renewal does not advance both validity dates.")
        token = str(uuid.uuid4())
        try:
            response = client.put_secret_value(
                SecretId=self.arn, ClientRequestToken=token, VersionStages=["TROVECANDIDATE"],
                SecretString=json.dumps({"tls.crt": candidate.chain, "tls.key": candidate.key}),
            )
            require(response["ARN"] == self.arn and response["VersionId"] == token
                    and response["VersionStages"] == ["TROVECANDIDATE"], "Unexpected write receipt.")
            require(self._read(client, token, "TROVECANDIDATE") == candidate, "Stored candidate differs.")
            # A competing publisher can move the candidate label. Only the writer
            # whose predecessor is still current can advance AWSCURRENT.
            response = client.update_secret_version_stage(
                SecretId=self.arn, VersionStage="AWSCURRENT",
                RemoveFromVersionId=predecessor, MoveToVersionId=token,
            )
            require(response["ARN"] == self.arn, "Unexpected promotion receipt.")
            current = self.read(client, token)
            require(current == candidate, "Current certificate differs.")
            return token, current
        except Exception:
            raise Refused(f"Reconcile certificate version {token} before retrying.") from None
