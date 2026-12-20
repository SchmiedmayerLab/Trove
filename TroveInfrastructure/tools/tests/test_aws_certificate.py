# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""In-memory certificates and a versioned store. No cloud, cluster or files."""

import base64
import copy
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


def issue(hostname, start, end, issuer=None, *, constraints=True, key_usage=True, digital_signature=True,
          eku=(ExtendedKeyUsageOID.SERVER_AUTH,), leaf_ca=False):
    key = ec.generate_private_key(ec.SECP256R1())
    subject = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, hostname)])
    ca = issuer is None
    signer = key if ca else issuer[0]
    builder = (x509.CertificateBuilder().subject_name(subject).issuer_name(subject if ca else issuer[1].subject)
               .public_key(key.public_key()).serial_number(x509.random_serial_number())
               .not_valid_before(NOW + timedelta(days=start)).not_valid_after(NOW + timedelta(days=end))
               .add_extension(x509.SubjectKeyIdentifier.from_public_key(key.public_key()), critical=False)
               .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(signer.public_key()), critical=False))
    if constraints:
        builder = builder.add_extension(x509.BasicConstraints(ca=ca or leaf_ca, path_length=None), critical=True)
    if key_usage:
        builder = builder.add_extension(x509.KeyUsage(digital_signature, False, False, False, False, ca, ca, None, None), critical=True)
    if ca:
        return key, builder.sign(signer, hashes.SHA256())
    builder = builder.add_extension(x509.SubjectAlternativeName([x509.DNSName(hostname)]), critical=False)
    if eku is not None:
        builder = builder.add_extension(x509.ExtendedKeyUsage(eku), critical=False)
    leaf = builder.sign(signer, hashes.SHA256())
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

    def test_leaf_policy_matches_publisher(self):
        for options in ({"constraints": False}, {"leaf_ca": True}, {"key_usage": False}, {"digital_signature": False},
                        {"eku": None}, {"eku": (ExtendedKeyUsageOID.CLIENT_AUTH,)}):
            with self.subTest(options=options), self.assertRaises(Refused):
                self.store.validate(issue(HOST, -1, 20, self.ca, **options))
        self.store.validate(issue(HOST, -1, 20, self.ca,
                                  eku=(ExtendedKeyUsageOID.SERVER_AUTH, ExtendedKeyUsageOID.CLIENT_AUTH)))

    def test_exact_pem_and_order_match_publisher(self):
        chain, key = self.first["tls.crt"], self.first["tls.key"]
        for pair in ({"tls.crt": chain + "garbage", "tls.key": key},
                     {"tls.crt": " " + chain, "tls.key": key},
                     {"tls.crt": chain + "\n" + chain, "tls.key": key},
                     {"tls.crt": chain, "tls.key": key + "\n" + key},
                     {"tls.crt": chain, "tls.key": key + " "},
                     {"tls.crt": chain.replace("\n", "\n\n", 1), "tls.key": key},
                     {"tls.crt": chain, "tls.key": key.replace("\n", "\n\n", 1)}):
            with self.assertRaises(Refused):
                self.store.validate(pair)
        self.store.validate({"tls.crt": "\r\n" + chain.replace("\n", "\r\n"),
                             "tls.key": key.replace("\n", "\r\n") + "\r\n"})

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
            metadata = {"ARN": ARN, "Tags": [OWNER, {"Key": "Environment", "Value": env}, {"Key": "Hostname", "Value": host}]}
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
        hostname = {"Key": "Hostname", "Value": HOST}
        for change in ({"Tags": []}, {"Tags": [OWNER]}, {"Tags": [tag]},
                       {"Tags": [tag, tag, OWNER]}, {"Tags": [tag, OWNER, OWNER]},
                       {"Tags": [wrong_env, OWNER]}, {"Tags": [tag, wrong_owner]},
                       {"Tags": [wrong_env, tag, OWNER]}, {"Tags": [wrong_owner, OWNER, tag]},
                       {"Tags": [tag, OWNER]}, {"Tags": [tag, OWNER, {"Key": "Hostname", "Value": "other.example.org"}]},
                       {"Tags": [tag, OWNER, hostname, hostname]},
                       {"DeletedDate": "2026-12-19"}, {"ARN": ARN + "other"}):
            metadata = {"ARN": ARN, "Tags": [tag, OWNER, hostname], **change}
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
        self.client.registration = {}
        cluster = "00000001-1234-1234-1234-123456789012"
        namespace = {"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": "kube-system", "uid": cluster}}
        for group in ({}, {"group": ""}, {"group": "other.example.org"}):
            issuer = {"kind": "ClusterIssuer", "name": "letsencrypt-prod", **group}
            certificate = {"spec": {"issuerRef": issuer, "secretName": "trove-main-tls-secret", "dnsNames": [HOST]}}
            with (self.subTest(group=group), patch.object(check, "cluster_get", side_effect=[namespace, certificate]) as get,
                  patch.object(check, "Reader", return_value=self.client)):
                with self.assertRaisesRegex(Refused, "issuer"):
                    check.verify(self.store, V1, legacy_migration=True, cluster_uid_pin=cluster)
                self.assertEqual([call.args for call in get.call_args_list],
                                 [("namespace", "kube-system"), ("certificate", "trove-main-tls-cert")])
                self.assertEqual(self.client.events, [])

    def test_registered_publisher_verification_pins_immutable_role(self):
        import certificate_publisher_identity as identity
        role_id = "AROA" + "1" * 17
        issuer = "oidc.eks.us-west-2.amazonaws.com/id/EXAMPLE"
        name = identity.publisher_role_name("dev", "dev-1", issuer)
        role = {
            "Arn": f"arn:aws:iam::111122223333:role/{name}", "RoleName": name, "RoleId": role_id, "Path": "/",
            "AssumeRolePolicyDocument": identity.publisher_trust("111122223333", issuer),
            "PermissionsBoundary": {"PermissionsBoundaryArn": "arn:aws:iam::111122223333:policy/trove-dev-boundary"},
        }
        cluster = {"name": "trove-dev", "status": "ACTIVE", "arn": "arn:aws:eks:us-west-2:111122223333:cluster/trove-dev",
                   "identity": {"oidc": {"issuer": "https://" + issuer}}}
        resource_policy = {"ARN": ARN, "Name": "tls-certificate",
                           "ResourcePolicy": json.dumps(identity.retained_policy(ARN, "dev", role_id))}
        replies = [{"cluster": cluster}, {"Role": role},
                   {"PolicyNames": ["certificate-publisher"], "IsTruncated": False},
                   {"AttachedPolicies": [], "IsTruncated": False},
                   {"RoleName": name, "PolicyName": "certificate-publisher",
                    "PolicyDocument": identity.publisher_policy(ARN, "dev", HOST, "dev-1")},
                   resource_policy]
        registration = {"ActiveGeneration": "dev-1"}
        with patch.object(check.Reader, "_read", side_effect=replies) as read:
            reader = SimpleNamespace(_read=read)
            check.verify_publisher(reader, self.store, registration, role_id)
            self.assertEqual(read.call_count, len(replies))
        with patch.object(check.Reader, "_read", side_effect=replies) as read:
            with self.assertRaisesRegex(Refused, "immutable"):
                check.verify_publisher(SimpleNamespace(_read=read), self.store, registration, None)
            read.assert_not_called()
        with patch.dict(role, {"RoleId": "AROA" + "2" * 17}), patch.object(check.Reader, "_read", side_effect=replies) as read:
            with self.assertRaisesRegex(Refused, "identity"):
                check.verify_publisher(SimpleNamespace(_read=read), self.store, registration, role_id)

    def registered_verification(self):
        self.enterContext(patch.object(check, "verify_publisher"))
        cluster = "00000001-1234-1234-1234-123456789012"
        target = "00000002-1234-1234-1234-123456789012"
        registration = dict(ActiveGeneration="dev-1", ClusterUID=cluster, ServingSecretUID=target, ServingBootstrap="ready")
        certificate = {"spec": {"issuerRef": {"kind": "ClusterIssuer", "name": "letsencrypt-prod", "group": "cert-manager.io"},
                                "secretName": "trove-main-tls-issued", "dnsNames": [HOST]}}
        secret = {"apiVersion": "v1", "kind": "Secret", "type": "kubernetes.io/tls",
                  "metadata": {"name": "trove-main-tls-secret", "namespace": "trove", "uid": target, "resourceVersion": "1",
                               "annotations": {check.GENERATION: "dev-1", check.VERSION: V1}},
                  "data": {k: base64.b64encode(v.encode()).decode() for k, v in self.first.items()}}
        namespace = {"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": "kube-system", "uid": cluster}}
        self.client.registration = registration
        self.client.read_registration = lambda: self.client.registration.copy()
        return registration, namespace, certificate, secret

    def test_verifier_rejects_a_changed_serving_secret(self):
        registration, namespace, certificate, secret = self.registered_verification()
        identity = {"Account": "111122223333", "Arn": "arn:aws:sts::111122223333:assumed-role/trove-dev-deployer/session"}
        metadata = {"ARN": ARN, "Tags": [{"Key": "Environment", "Value": "dev"}, {"Key": "Hostname", "Value": HOST}, OWNER,
                                        {"Key": check.INTENT, "Value": check.confirmed_registration_intent(registration)},
                                        *[{"Key": k, "Value": v} for k, v in registration.items()]]}
        value = self.client.get_secret_value(SecretId=ARN, VersionId=V1, VersionStage="AWSCURRENT")
        with (patch.dict(check.os.environ, TROVE_ENVIRONMENT="dev", AWS_REGION="us-west-2"),
              patch.object(check.Reader, "_read", side_effect=[identity, metadata, value, metadata, value]),
              patch.object(check, "cluster_get", side_effect=[namespace, certificate, secret, secret, certificate, namespace]) as get):
            self.assertEqual(check.verify(self.store, V1), self.store.validate(self.first).fingerprint)
            self.assertNotIn(("secret", "trove-main-tls-issued"), [call.args for call in get.call_args_list])
        with (patch.object(check, "cluster_get") as get,
              patch.object(check, "Reader", return_value=self.client)):
            changed = copy.deepcopy(secret)
            changed["metadata"]["resourceVersion"] = "2"
            get.side_effect = [namespace, certificate, secret, changed]
            with self.assertRaises(Refused):
                check.verify(self.store, V1)
            self.client.values[V1] = json.dumps(self.second)
            get.side_effect = [namespace, certificate, secret]
            with self.assertRaisesRegex(Refused, "differ"):
                check.verify(self.store, V1)

    def test_registered_verifier_refuses_unregistered_or_mismatched_layout(self):
        registration, namespace, certificate, secret = self.registered_verification()
        with patch.object(check, "Reader", return_value=self.client):
            for target, wrong in ((registration, {"ServingBootstrap": "empty"}),
                                  (namespace["metadata"], {"uid": "00000003-1234-1234-1234-123456789012"}),
                                  (certificate["spec"], {"secretName": "trove-main-tls-secret"}),
                                  (secret["metadata"], {"uid": "00000003-1234-1234-1234-123456789012"}),
                                  (secret["metadata"]["annotations"], {check.GENERATION: "dev-2"}),
                                  (secret["metadata"]["annotations"], {check.VERSION: "2" * 32})):
                with self.subTest(wrong=wrong), patch.dict(target, wrong), patch.object(
                        check, "cluster_get", side_effect=[namespace, certificate, secret, secret, certificate, namespace]):
                    with self.assertRaises(Refused):
                        check.verify(self.store, V1)
            with patch.dict(registration, {}, clear=True), patch.object(check, "cluster_get") as get:
                with self.assertRaises(Refused):
                    check.verify(self.store, V1)
                get.assert_not_called()

    def test_legacy_verification_is_explicit_and_cannot_accept_generation_annotations(self):
        registration, namespace, certificate, secret = self.registered_verification()
        cluster = namespace["metadata"]["uid"]
        certificate["spec"]["secretName"] = "trove-main-tls-secret"
        with patch.object(check, "Reader", return_value=self.client), patch.dict(registration, {}, clear=True):
            with patch.object(check, "cluster_get", side_effect=[namespace, certificate, secret]):
                with self.assertRaises(Refused):
                    check.verify(self.store, V1, legacy_migration=True, cluster_uid_pin=cluster)
            secret["metadata"]["annotations"] = {}
            with self.assertRaises(Refused):
                check.verify(self.store, V1, legacy_migration=True)
            with patch.object(check, "cluster_get", side_effect=[namespace, certificate, secret, secret, certificate, namespace]):
                self.assertEqual(check.verify(self.store, V1, legacy_migration=True, cluster_uid_pin=cluster),
                                 self.store.validate(self.first).fingerprint)

    def test_registered_verifier_rechecks_cluster_store_and_current_version(self):
        registration, namespace, certificate, secret = self.registered_verification()
        changed_namespace = copy.deepcopy(namespace)
        changed_namespace["metadata"]["uid"] = "00000003-1234-1234-1234-123456789012"
        with patch.object(check, "Reader", return_value=self.client):
            changed_certificate = copy.deepcopy(certificate)
            changed_certificate["spec"]["secretName"] = "trove-main-tls-secret"
            with patch.object(check, "cluster_get", side_effect=[namespace, certificate, secret, secret, changed_certificate]):
                with self.assertRaises(Refused):
                    check.verify(self.store, V1)
            with patch.object(check, "cluster_get", side_effect=[namespace, certificate, secret, secret, certificate, changed_namespace]):
                with self.assertRaises(Refused):
                    check.verify(self.store, V1)
            with patch.object(self.client, "read_registration", return_value=dict(registration, ActiveGeneration="dev-2")):
                with patch.object(check, "cluster_get", side_effect=[namespace, certificate, secret, secret, certificate, namespace]):
                    with self.assertRaises(Refused):
                        check.verify(self.store, V1)
            def move_current(event):
                if self.client.events.count("AWSCURRENT") == 2:
                    self.client.labels["AWSCURRENT"] = "2" * 32
            self.client.events.clear()
            self.client.interrupt = move_current
            with patch.object(check, "cluster_get", side_effect=[namespace, certificate, secret, secret, certificate, namespace]):
                with self.assertRaises(Refused):
                    check.verify(self.store, V1)

    def test_verifier_refuses_pending_or_lost_registration_intent(self):
        registration, _, _, _ = self.registered_verification()
        identity = {"Account": "111122223333", "Arn": "arn:aws:sts::111122223333:assumed-role/trove-dev-deployer/session"}
        base = [{"Key": "Environment", "Value": "dev"}, {"Key": "Hostname", "Value": HOST}, OWNER]
        registered = [{"Key": k, "Value": v} for k, v in registration.items()]
        complete = check.confirmed_registration_intent(registration)
        self.assertEqual(complete, f"registered:dev-1:{registration['ClusterUID']}:{registration['ServingSecretUID']}:ready")
        empty = check.confirmed_registration_intent(dict(registration, ServingBootstrap="empty"))
        for tags in (registered, [{"Key": check.INTENT, "Value": "retained:pending"}],
                     registered + [{"Key": check.INTENT, "Value": "legacy:pending"}],
                     registered + [{"Key": check.INTENT, "Value": "ready:" + "a" * 64}],
                     registered + [{"Key": check.INTENT, "Value": empty}],
                     registered + [{"Key": check.INTENT, "Value": complete.removesuffix(":ready")}],
                     [{"Key": check.INTENT, "Value": complete}],
                     registered + [{"Key": check.INTENT, "Value": "registered:other"}],
                     registered + [{"Key": check.INTENT, "Value": complete}, {"Key": "Unexpected", "Value": "extra"}],
                     [{"Key": "Unexpected", "Value": "extra"}]):
            metadata = {"ARN": ARN, "Tags": base + tags}
            for mode in ({}, {"stored_only": True}, {"legacy_migration": True, "cluster_uid_pin": registration["ClusterUID"]}):
                with (self.subTest(tags=tags, mode=mode), patch.dict(check.os.environ, TROVE_ENVIRONMENT="dev", AWS_REGION="us-west-2"),
                      patch.object(check.Reader, "_read", side_effect=[identity, metadata]) as read,
                      patch.object(check, "cluster_get") as cluster):
                    with self.assertRaisesRegex(Refused, "registration"):
                        check.verify(self.store, V1, **mode)
                    self.assertEqual(read.call_count, 2)
                    cluster.assert_not_called()
