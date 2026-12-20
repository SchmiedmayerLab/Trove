# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Validate a pinned Secrets Manager certificate version and fence a renewal against it.

The caller supplies the environment's trusted ARN, version and trust anchors independently
of the material being checked. No credentials, filesystem or cluster access in this module.
"""

from dataclasses import dataclass, field
from datetime import datetime
import json
import re
import uuid

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.x509.verification import PolicyBuilder, Store


class Refused(Exception):
    """Safe to report without the SDK response or certificate material."""


def require(condition, message):
    if not condition:
        raise Refused(message)


def unique_fields(items):
    require(len(dict(items)) == len(items), "Duplicate certificate field.")
    return dict(items)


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
            require(re.fullmatch(r"(?:-----BEGIN CERTIFICATE-----[A-Za-z0-9+/=\r\n]+-----END CERTIFICATE-----\s*)+",
                                 chain), "Invalid certificate chain.")
            require(re.fullmatch(r"-----BEGIN ((?:EC |RSA )?PRIVATE KEY)-----[A-Za-z0-9+/=\r\n]+-----END \1-----\s*",
                                 key), "Invalid private key.")
            leaf, *intermediates = x509.load_pem_x509_certificates(chain.encode("ascii"))
            name = x509.DNSName(self.hostname)
            verifier = PolicyBuilder().store(self.roots).build_server_verifier(name)
            verified = verifier.verify(leaf, intermediates)
            require(verified[:-1] == [leaf, *intermediates], "Unexpected chain order or extra certificate.")
            names = leaf.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
            require(list(names) == [name], "Expected only the deployment hostname.")
            private = serialization.load_pem_private_key(key.encode("ascii"), password=None)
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
