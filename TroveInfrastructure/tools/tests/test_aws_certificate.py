# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""In-memory certificates and a versioned store. No cloud, cluster or files."""

import base64
from datetime import datetime, timedelta, timezone
import io
import json
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID
from cryptography.x509.verification import Store

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from aws_certificate import CertificateStore, Refused
import verify_aws_certificate as check


HOST = "dev.example.org"
ARN = "arn:aws:secretsmanager:us-west-2:111122223333:secret:tls-certificate-AbCdEf"
V1 = "1" * 32
NOW = datetime.now(timezone.utc)
OWNER = {"Key": "managed-by", "Value": "external-secrets"}


def issue(hostname, start, end, issuer=None):
    key = ec.generate_private_key(ec.SECP256R1())
    subject = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, hostname)])
    ca = issuer is None
    signer = key if ca else issuer[0]
    builder = (x509.CertificateBuilder().subject_name(subject).issuer_name(subject if ca else issuer[1].subject)
               .public_key(key.public_key()).serial_number(x509.random_serial_number())
               .not_valid_before(NOW + timedelta(days=start)).not_valid_after(NOW + timedelta(days=end))
               .add_extension(x509.BasicConstraints(ca=ca, path_length=None), critical=True)
               .add_extension(x509.KeyUsage(True, False, False, False, False, ca, ca, None, None), critical=True)
               .add_extension(x509.SubjectKeyIdentifier.from_public_key(key.public_key()), critical=False)
               .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(signer.public_key()), critical=False))
    if ca:
        return key, builder.sign(signer, hashes.SHA256())
    leaf = (builder.add_extension(x509.SubjectAlternativeName([x509.DNSName(hostname)]), critical=False)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
            .sign(signer, hashes.SHA256()))
    return {"tls.crt": leaf.public_bytes(serialization.Encoding.PEM).decode(),
            "tls.key": key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                        serialization.NoEncryption()).decode()}


class Versions:
    def __init__(self, initial):
        self.values = {V1: json.dumps(initial)}
        self.labels = {"AWSCURRENT": V1}
        self.events = []
        self.interrupt = lambda event: None

    def event(self, event):
        self.events.append(event)
        self.interrupt(event)

    def get_secret_value(self, *, SecretId, VersionId, VersionStage):
        self.event(VersionStage)
        if SecretId != ARN or self.labels.get(VersionStage) != VersionId:
            raise ValueError("Stale version")
        return {"ARN": ARN, "VersionId": VersionId, "VersionStages": [VersionStage],
                "SecretString": self.values[VersionId]}

    def put_secret_value(self, *, SecretId, ClientRequestToken, SecretString, VersionStages):
        self.event("before write")
        if SecretId != ARN or VersionStages != ["TROVECANDIDATE"] or ClientRequestToken in self.values:
            raise ValueError("Invalid write")
        self.values[ClientRequestToken] = SecretString
        self.labels["TROVECANDIDATE"] = ClientRequestToken
        self.event("after write")
        return {"ARN": ARN, "VersionId": ClientRequestToken, "VersionStages": VersionStages}

    def update_secret_version_stage(self, *, SecretId, VersionStage, RemoveFromVersionId, MoveToVersionId):
        self.event("before promotion")
        if SecretId != ARN or VersionStage != "AWSCURRENT" or self.labels[VersionStage] != RemoveFromVersionId:
            raise ValueError("Stale writer")
        self.labels[VersionStage] = MoveToVersionId
        self.event("after promotion")
        return {"ARN": ARN}


class CertificateTests(unittest.TestCase):
    def setUp(self):
        self.ca = issue("Test CA", -50, 100)
        self.first = issue(HOST, -20, 20, self.ca)
        self.second = issue(HOST, -1, 39, self.ca)
        self.store = CertificateStore(ARN, HOST, Store([self.ca[1]]), "dev")
        self.client = Versions(self.first)

    def test_promote_then_rebuild_and_retry_without_writing(self):
        token, current = self.store.promote(self.client, V1, self.second)
        self.assertEqual(self.client.events, ["AWSCURRENT", "before write", "after write", "TROVECANDIDATE",
                                              "before promotion", "after promotion", "AWSCURRENT"])
        self.assertEqual(current, self.store.read(self.client, token))
        self.assertEqual(self.store.promote(self.client, token, self.second), (token, current))
        self.assertNotIn(self.second["tls.key"], repr(current))
        with self.assertRaises(Refused):
            self.store.promote(self.client, token, self.first)
        self.assertEqual(len(self.client.values), 2)

    def test_rejects_invalid_or_stale_material_before_writing(self):
        for candidate in ({}, {"tls.key": ""}, {**self.second, "tls.key": self.first["tls.key"]},
                          {**self.second, "tls.key": self.second["tls.key"] * 2},
                          {**self.second, "tls.crt": self.second["tls.crt"] * 2},
                          issue("other.example.org", -1, 39, self.ca), issue("*.example.org", -1, 39, self.ca),
                          issue(HOST, -1, 39, issue("Other CA", -50, 100)), issue(HOST, -2, -1, self.ca),
                          issue(HOST, 1, 39, self.ca), issue(HOST, -21, 39, self.ca), issue(HOST, -1, 19, self.ca)):
            with self.assertRaises(Refused):
                self.store.promote(self.client, V1, candidate)
        self.assertEqual(set(self.client.values), {V1})

    def test_restore_rejects_changed_identity_missing_history_and_malformed_pair(self):
        for environment in ("", "tlsrehearsal"):
            with self.assertRaises(Refused):
                CertificateStore(ARN, HOST, self.store.roots, environment)
        with self.assertRaises(Refused):
            CertificateStore(ARN, "tlsrehearsal.example.org", self.store.roots, "staging")
        for arn in ("tls-certificate", ARN[:-6] + "??????", ARN[:-6] + "newARN"):
            with self.assertRaises(Refused):
                CertificateStore(arn, HOST, self.store.roots, "dev").read(self.client, V1)
        for raw in (None, "", "{}", '{"tls.key":"a","tls.key":"b"}', "[]"):
            self.client.values[V1] = raw
            with self.assertRaises(Refused):
                self.store.read(self.client, V1)
        self.client.values.clear()
        with self.assertRaises(Refused):
            self.store.read(self.client, V1)
        self.assertEqual(self.client.values, {})

    def test_mismatched_readback_never_returns_material(self):
        for stage in ("TROVECANDIDATE", "AWSCURRENT"):
            with self.subTest(stage=stage):
                client = Versions(self.first)

                def substitute(event):
                    if event == stage and len(client.events) > 1:
                        client.values[client.labels[stage]] = json.dumps(self.first)

                client.interrupt = substitute
                with self.assertRaises(Refused):
                    self.store.promote(client, V1, self.second)
                if stage == "TROVECANDIDATE":
                    self.assertEqual(client.labels["AWSCURRENT"], V1)

    def test_stale_writer_cannot_replace_a_competing_promotion(self):
        def compete(event):
            if event == "before promotion":
                self.client.interrupt = lambda event: None
                self.winner, _ = self.store.promote(self.client, V1, issue(HOST, -2, 37, self.ca))
        self.client.interrupt = compete
        with self.assertRaises(Refused):
            self.store.promote(self.client, V1, self.second)
        self.assertEqual(self.client.labels["AWSCURRENT"], self.winner)

    def test_interruption_never_returns_a_pair_and_recovery_reads_only_current(self):
        for point in ("AWSCURRENT", "before write", "after write", "TROVECANDIDATE", "before promotion",
                      "after promotion", "readback"):
            with self.subTest(point=point):
                client = Versions(self.first)

                def stop(event):
                    if event == point or (point == "readback" and event == "AWSCURRENT" and len(client.events) > 1):
                        raise ValueError(self.second["tls.key"])

                client.interrupt = stop
                with self.assertRaises(Refused) as error:
                    self.store.promote(client, V1, self.second)
                self.assertNotIn(self.second["tls.key"], str(error.exception))
                client.interrupt = lambda event: None
                version = client.labels["AWSCURRENT"]
                advanced = point in ("after promotion", "readback")
                self.assertEqual(version != V1, advanced)
                expected = self.second if advanced else self.first
                self.assertEqual(self.store.read(client, version), self.store.validate(expected))

    def test_stored_only_checks_trusted_environments_without_deployment_secrets_or_cluster(self):
        for env in ("dev", "staging", "prod"):
            host = f"{env}.example.org"
            store = CertificateStore(ARN, host, self.store.roots, env)
            pair = issue(host, -1, 20, self.ca)
            role = f"arn:aws:sts::111122223333:assumed-role/trove-{env}-deployer/session"
            identity = {"Account": "111122223333", "Arn": role}
            metadata = {"ARN": ARN, "Tags": [OWNER, {"Key": "Environment", "Value": env}]}
            value = Versions(pair).get_secret_value(SecretId=ARN, VersionId=V1, VersionStage="AWSCURRENT")
            with (self.subTest(env=env), patch.dict(check.os.environ, TROVE_ENVIRONMENT=env, AWS_REGION="us-west-2"),
                  patch.object(check.subprocess, "run") as run):
                run.side_effect = [SimpleNamespace(returncode=0, stdout=json.dumps(reply)) for reply in (identity, metadata, value)]
                self.assertEqual(check.verify(store, V1, stored_only=True), store.validate(pair).fingerprint)
                self.assertEqual([call.args[0][5:] for call in run.call_args_list], [
                    ["sts", "get-caller-identity"],
                    ["secretsmanager", "describe-secret", "--secret-id", ARN],
                    ["secretsmanager", "get-secret-value", "--secret-id", ARN, "--version-id", V1,
                     "--version-stage", "AWSCURRENT"],
                ])

    def test_verifier_requires_explicit_environment_even_with_wrapper_default(self):
        args = ["verify_aws_certificate.py", "--hostname", HOST, "--version", V1, "--arn", ARN,
                "--trust-roots", "unused.pem"]
        with (patch.dict(check.os.environ, TROVE_ENVIRONMENT="dev", AWS_REGION="us-west-2"),
              patch.object(sys, "argv", args), patch.object(sys, "stderr", io.StringIO()) as stderr,
              patch.object(check.subprocess, "run") as run):
            with self.assertRaises(SystemExit) as stopped:
                check.main()
            self.assertEqual(stopped.exception.code, 2)
            self.assertIn("--environment", stderr.getvalue())
            run.assert_not_called()

    def test_unverified_store_metadata_stops_before_cluster_or_value_reads(self):
        tag = {"Key": "Environment", "Value": "dev"}
        identity = {"Account": "111122223333", "Arn": "arn:aws:sts::111122223333:assumed-role/trove-dev-deployer/session"}
        wrong_env = {"Key": "Environment", "Value": "staging"}
        wrong_owner = {"Key": "managed-by", "Value": "other"}
        for change in ({"Tags": []}, {"Tags": [OWNER]}, {"Tags": [tag]},
                       {"Tags": [tag, tag, OWNER]}, {"Tags": [tag, OWNER, OWNER]},
                       {"Tags": [wrong_env, OWNER]}, {"Tags": [tag, wrong_owner]},
                       {"Tags": [wrong_env, tag, OWNER]}, {"Tags": [wrong_owner, OWNER, tag]},
                       {"DeletedDate": "2026-12-19"}, {"ARN": ARN + "other"}):
            metadata = {"ARN": ARN, "Tags": [tag, OWNER], **change}
            for stored_only in (True, False):
                with (self.subTest(change=change, stored_only=stored_only),
                      patch.dict(check.os.environ, TROVE_ENVIRONMENT="dev", AWS_REGION="us-west-2"),
                      patch.object(check.subprocess, "run") as run):
                    run.side_effect = [SimpleNamespace(returncode=0, stdout=json.dumps(reply))
                                       for reply in (identity, metadata)]
                    with self.assertRaisesRegex(Refused, "certificate store"):
                        check.verify(self.store, V1, stored_only=stored_only)
                    self.assertEqual([call.args[0][5:] for call in run.call_args_list], [
                        ["sts", "get-caller-identity"],
                        ["secretsmanager", "describe-secret", "--secret-id", ARN],
                    ])

    def test_wrong_environment_or_role_cannot_read_either_pair(self):
        with (patch.dict(check.os.environ, TROVE_ENVIRONMENT="tlsrehearsal", AWS_REGION="us-west-2"),
              patch.object(check.subprocess, "run") as run):
            with self.assertRaises(Refused):
                check.verify(self.store, V1)
            run.assert_not_called()
            check.os.environ["TROVE_ENVIRONMENT"] = "dev"
            identity = {"Account": "111122223333",
                        "Arn": "arn:aws:sts::111122223333:assumed-role/trove-tlsrehearsal-deployer/session"}
            run.return_value = SimpleNamespace(returncode=0, stdout=json.dumps(identity))
            with self.assertRaises(Refused):
                check.verify(self.store, V1, stored_only=True)
            self.assertEqual(run.call_count, 1)
            self.assertEqual(run.call_args.args[0][-2:], ["sts", "get-caller-identity"])

    def test_verifier_requires_the_cert_manager_issuer_group_before_either_pair(self):
        for group in ({}, {"group": ""}, {"group": "other.example.org"}):
            issuer = {"kind": "ClusterIssuer", "name": "letsencrypt-prod", **group}
            certificate = {"spec": {"issuerRef": issuer, "secretName": "trove-main-tls-secret", "dnsNames": [HOST]}}
            with (self.subTest(group=group), patch.object(check, "cluster_get", return_value=certificate) as get,
                  patch.object(check, "Reader", return_value=self.client)):
                with self.assertRaisesRegex(Refused, "issuer"):
                    check.verify(self.store, V1)
                get.assert_called_once_with("certificate", "trove-main-tls-cert")
                self.assertEqual(self.client.events, [])

    def test_verifier_rejects_a_changed_serving_secret(self):
        certificate = {"spec": {"issuerRef": {"kind": "ClusterIssuer", "name": "letsencrypt-prod", "group": "cert-manager.io"},
                                "secretName": "trove-main-tls-secret", "dnsNames": [HOST]}}
        secret = {"type": "kubernetes.io/tls", "metadata": {"resourceVersion": "1"},
                  "data": {k: base64.b64encode(v.encode()).decode() for k, v in self.first.items()}}
        identity = {"Account": "111122223333", "Arn": "arn:aws:sts::111122223333:assumed-role/trove-dev-deployer/session"}
        metadata = {"ARN": ARN, "Tags": [{"Key": "Environment", "Value": "dev"}, OWNER]}
        value = self.client.get_secret_value(SecretId=ARN, VersionId=V1, VersionStage="AWSCURRENT")
        with (patch.dict(check.os.environ, TROVE_ENVIRONMENT="dev", AWS_REGION="us-west-2"),
              patch.object(check.Reader, "_read", side_effect=[identity, metadata, value]),
              patch.object(check, "cluster_get", side_effect=[certificate, secret, secret])):
            self.assertEqual(check.verify(self.store, V1), self.store.validate(self.first).fingerprint)
        with (patch.object(check, "cluster_get") as get,
              patch.object(check, "Reader", return_value=self.client)):
            get.side_effect = [certificate, secret, {"metadata": {"resourceVersion": "2"}}]
            with self.assertRaises(Refused):
                check.verify(self.store, V1)
            self.client.values[V1] = json.dumps(self.second)
            get.side_effect = [certificate, secret]
            with self.assertRaisesRegex(Refused, "differ"):
                check.verify(self.store, V1)
