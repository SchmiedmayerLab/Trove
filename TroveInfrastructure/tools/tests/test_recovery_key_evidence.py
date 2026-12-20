# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Execute the metadata projections on an in-memory subset of the migrated schema."""

from dataclasses import replace
import json
from pathlib import Path
import sqlite3
import sys
import unittest
from unittest.mock import patch
from uuid import UUID

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import recovery_checkpoint as cp  # noqa: E402
import recovery_key_evidence as evidence  # noqa: E402
from test_recovery_checkpoint import DAY as NOW, Fixture, POLICY, SCOPE  # noqa: E402


ENV, GEN = SCOPE.environment, SCOPE.generation
GROUP, TEAM, PLATFORM, OLD, NEW, ORPHAN, ROTATION = (str(UUID(int=0xabc00 + i)) for i in range(3, 10))
OTHER = replace(SCOPE, generation=str(UUID(int=10)))
TEAM_NAME = f"fixture-team-{GROUP}-{TEAM}"
PLATFORM_NAME = f"fixture-platform-{PLATFORM}"
PLATFORM_TARGET = "fixture-route"
PLATFORM_TARGET_REVISION = "1:" + "a" * 64
PLATFORM_BINDING = evidence.PlatformCredentialBinding(
    PLATFORM, PLATFORM_TARGET, PLATFORM_TARGET_REVISION, "aws-secrets-manager/us-west-2/" + PLATFORM_NAME,
)


RECEIPT = {
    "id": TEAM.upper(), "credentialRevision": OLD.upper(), "routeID": "fixture-route", "label": "Fixture",
    "status": "awaitingApproval", "routeGeneration": 1, "routeRevision": "review-1", "evidenceSHA256": "a" * 64,
}
APPROVAL = {
    "id": GEN.upper(), "route_generation": 1, "route_revision": "review-1", "evidence_sha256": "a" * 64,
    "valid_from": 790000000.5, "valid_until": 790000060.5,
}


def ref(name, version):
    return cp.KeyRef(f"arn:aws:secretsmanager:us-west-2:123456789012:secret:{name}-Ab1234", version)


def retained(name, version, purpose, *ids):
    return cp.KeyVersion(SCOPE, ref(name, version), NOW, tuple(cp.KeyIdentity(purpose, key) for key in ids),
                         False, True, False)


SOURCE = retained("source-identity-keyring", ENV, "source-identity", "wrap-old", "wrap-new", "unused")
INFERENCE = retained("inference-keyring", GEN, "inference", "command", "rotation.v2", "old-envelope", "new-envelope")
TEAM_OLD = retained(TEAM_NAME, OLD, "inference-credential", OLD)
TEAM_NEW = retained(TEAM_NAME, NEW, "inference-credential", NEW)
PLATFORM_OLD = retained(PLATFORM_NAME, ORPHAN, "platform-credential", ORPHAN)
PLATFORM_NEW = retained(PLATFORM_NAME, ROTATION, "platform-credential", ROTATION)
MANAGED = (TEAM_OLD, TEAM_NEW, PLATFORM_OLD, PLATFORM_NEW)
VERSIONS = (SOURCE, INFERENCE, *MANAGED)
ENVELOPES = tuple(
    evidence.CredentialEnvelope(SCOPE, version.ref, key,
                                PLATFORM_BINDING if version in (PLATFORM_OLD, PLATFORM_NEW) else None)
    for version, key in zip(MANAGED, ("old-envelope", "new-envelope", "old-envelope", "new-envelope"))
)


class Snapshot:
    """Adapt PostgreSQL transaction controls only. All SELECTs run unchanged."""

    autocommit = False

    def __init__(self, db):
        self.db = db
        self.statements = []
        self.closed = False
        self.settings = {"transaction_isolation": "repeatable read", "transaction_read_only": "on"}
        db.create_function("current_setting", 1, self.settings.get)

    def cursor(self):
        return self

    def execute(self, sql):
        self.statements.append(sql)
        if sql.startswith("SET TRANSACTION"):
            self.db.execute("PRAGMA query_only = ON")
            self.db.execute("BEGIN")
        elif not sql.startswith("SET LOCAL"):
            self.result = self.db.execute(sql)

    def fetchall(self):
        return self.result.fetchall()

    def rollback(self):
        self.db.rollback()

    def close(self):
        self.rollback()
        self.db.execute("PRAGMA query_only = OFF")
        self.closed = True


class KeyEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.db = self.database()
        self.connection = Snapshot(self.db)

    def database(self):
        db = sqlite3.connect(":memory:", isolation_level=None)
        self.addCleanup(db.close)
        db.executescript("""
            ATTACH ':memory:' AS public;
            CREATE TABLE public.recovery_environment(environment_id, generation);
            CREATE TABLE public.source_bindings(id, participant_id, key_id, key_epoch, identifier_root, repository_kind, revoked_at);
            CREATE TABLE public.source_identity_keys(source_id, participant_id, key_id, epoch, identifier_root, repository_system, repository_value);
            CREATE TABLE public.source_identity_key_envelopes(source_id, encryption_key_id, version, sequence);
            INSERT INTO public.source_bindings VALUES (1, 2, 3, '1', 'https://example.org/sources/1', 'healthkit', 'revoked');
            INSERT INTO public.source_identity_keys VALUES (1, 2, 3, '1', 'https://example.org/sources/1',
                                                           'https://example.org/sources/1/repository', 'healthkit');
            INSERT INTO public.source_identity_key_envelopes VALUES (1, 'wrap-old', 1, 1), (1, 'wrap-new', 1, 2);
            CREATE TABLE public.inference_connections(id, group_id, disabled_at, route_id, label);
            CREATE TABLE public.inference_route_registrations(route_id, generation, route_revision, evidence_sha256);
            CREATE TABLE public.inference_credential_versions(id, connection_id, state, secret_resource,
                                                             aws_secret_arn, aws_secret_version, secret_version);
            CREATE TABLE public.inference_credential_commands(revision_id, connection_id, group_id, key_id, receipt);
            CREATE TABLE public.integration_credentials(id, owner_group_id, adapter, operation, target,
                                                         target_revision, revocation_audit_id);
            CREATE TABLE public.integration_credential_versions(id, credential_id, state, secret_resource,
                                                               secret_arn, secret_version, key_id);
        """)
        db.execute("INSERT INTO public.recovery_environment VALUES (?, ?)", (ENV, GEN))
        db.execute("INSERT INTO public.inference_connections VALUES (?, ?, 'disabled', 'fixture-route', 'Fixture')", (TEAM, GROUP))
        db.execute("INSERT INTO public.inference_route_registrations VALUES ('fixture-route', 1, 'review-1', ?)", ("a" * 64,))
        db.execute("INSERT INTO public.inference_credential_commands VALUES (?, ?, ?, 'command', ?)",
                   (OLD, TEAM, GROUP, json.dumps(RECEIPT)))
        db.execute("""INSERT INTO public.integration_credentials
                      VALUES (?, NULL, 'inference', 'questionnaire-authoring', ?, ?, 'revoked')""",
                   (PLATFORM, PLATFORM_TARGET, PLATFORM_TARGET_REVISION))
        for key, state in ((TEAM_OLD, "retired"), (TEAM_NEW, "active")):
            db.execute("INSERT INTO public.inference_credential_versions VALUES (?, ?, ?, ?, ?, ?, NULL)",
                       (key.ref.version_id, TEAM, state, "aws-secrets-manager/us-west-2/" + TEAM_NAME,
                        key.ref.secret_id, key.ref.version_id))
        for key, state in ((PLATFORM_OLD, "orphan"), (PLATFORM_NEW, "active")):
            db.execute("INSERT INTO public.integration_credential_versions VALUES (?, ?, ?, ?, ?, ?, 'rotation.v2')",
                       (key.ref.version_id, PLATFORM, state, "aws-secrets-manager/us-west-2/" + PLATFORM_NAME,
                        key.ref.secret_id, key.ref.version_id))
        return db

    def read(self, versions=VERSIONS, envelopes=ENVELOPES):
        deps = evidence.read_dependencies(lambda: self.connection, SCOPE)
        return evidence.required_keys(deps, NOW, versions, envelopes)

    def test_exact_history_and_distinct_request_and_envelope_keys(self):
        result = self.read()
        expected = {cp.RequiredKey(item.purpose, item.key_id, version.ref)
                    for version in VERSIONS for item in version.identities if item.key_id != "unused"}
        self.assertEqual(result, tuple(sorted(expected, key=lambda item: (item.purpose, item.key_id))))
        statements = self.connection.statements
        self.assertEqual(statements[0], "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
        self.assertIn("SET LOCAL row_security = off", statements)
        self.assertIn("SET LOCAL statement_timeout = '15s'", statements)
        self.assertTrue(self.connection.closed)
        self.assertNotIn("fixture-route", cp.canonical_bytes(result).decode())
        self.assertIn(cp.RequiredKey("inference", "rotation.v2", INFERENCE.ref), result)

    def test_native_key_id_rules(self):
        self.assertEqual(evidence._identity("inference", "rotation.v2").key_id, "rotation.v2")
        self.assertEqual(evidence._identity("inference", "é" * 32).key_id, "é" * 32)
        for purpose, key in (("source-identity", "rotation.v2"), ("source-identity", "é"),
                             ("inference", "é" * 33), ("inference", ""), ("inference", None)):
            with self.assertRaises(cp.Refusal):
                evidence._identity(purpose, key)

    def test_repository_scope_is_native_and_exact(self):
        for column, value in (("repository_system", "https://example.org/sources/2/repository"),
                              ("repository_value", "sensorkit"), ("repository_value", "HealthKit")):
            with self.subTest(column=column), self.assertRaises(cp.Refusal):
                self.read_changed(f"UPDATE public.source_identity_keys SET {column} = ?", (value,))
        with self.assertRaises(cp.Refusal):
            self.read_changed("UPDATE public.source_bindings SET repository_kind = 'sensorkit'")

    def test_receipt_requires_exact_metadata_and_route_evidence(self):
        bad = ["accepted", "{}", "[]", '{"id":1,' + json.dumps(RECEIPT)[1:]]
        bad.extend(json.dumps({k: v for k, v in RECEIPT.items() if k != missing}) for missing in RECEIPT)
        for field, value in (("id", GROUP), ("credentialRevision", NEW), ("routeID", "other"),
                             ("label", 123), ("status", "ready"), ("status", "invalid"), ("extra", True),
                             ("routeGeneration", True), ("routeGeneration", 2), ("routeGeneration", 0),
                             ("routeRevision", "other"), ("evidenceSHA256", "b" * 64), ("lastFour", []),
                             ("routeRevision", None), ("evidenceSHA256", "A" * 64), ("disabledAt", 0)):
            bad.append(json.dumps(dict(RECEIPT, **{field: value})))
        for change in ({"valid_from": True}, {"valid_until": 0}, {"route_generation": 2},
                       {"route_revision": "other"}, {"evidence_sha256": "c" * 64}, {"id": "invalid"}):
            bad.append(json.dumps(dict(RECEIPT, status="ready", approval=APPROVAL | change)))
        for index, raw in enumerate(bad):
            with self.subTest(case=index), self.assertRaisesRegex(cp.Refusal, "Invalid or unresolved inference command receipt"):
                self.read_changed("UPDATE public.inference_credential_commands SET receipt = ?", (raw,))

    def test_historical_approved_receipt_survives_route_advance(self):
        self.db.execute("UPDATE public.inference_credential_commands SET receipt = ?",
                        (json.dumps(dict(RECEIPT, status="ready", approval=APPROVAL)),))
        self.db.execute("UPDATE public.inference_route_registrations SET generation = 2, route_revision = 'review-2', evidence_sha256 = ?",
                        ("b" * 64,))
        self.assertIn(cp.RequiredKey("inference", "command", INFERENCE.ref), self.read())

    def test_platform_binding_matches_each_independent_envelope(self):
        dependencies = evidence.read_dependencies(lambda: self.connection, SCOPE)
        bindings = {item.key.ref: item.platform_binding for item in dependencies.credentials}
        self.assertEqual(bindings, {
            TEAM_OLD.ref: None, TEAM_NEW.ref: None,
            PLATFORM_OLD.ref: PLATFORM_BINDING, PLATFORM_NEW.ref: PLATFORM_BINDING,
        })
        for field, value in (("target", "different-route"), ("target_revision", "2:" + "b" * 64),
                             ("credential_id", TEAM), ("resource", "different-resource")):
            changed = replace(ENVELOPES[-1], platform_binding=replace(PLATFORM_BINDING, **{field: value}))
            with self.subTest(field=field), self.assertRaisesRegex(cp.Refusal, "authenticated binding differs"):
                evidence.required_keys(dependencies, NOW, VERSIONS, (*ENVELOPES[:-1], changed))
        with self.assertRaisesRegex(cp.Refusal, "authenticated binding differs"):
            evidence.required_keys(dependencies, NOW, VERSIONS,
                                   (*ENVELOPES[:-1], replace(ENVELOPES[-1], platform_binding=None)))

    def test_platform_route_authority_change_requires_original_binding(self):
        self.db.execute("INSERT INTO public.inference_route_registrations VALUES ('different-route', 1, 'review-1', ?)",
                        ("a" * 64,))
        self.db.execute("UPDATE public.integration_credentials SET target = 'different-route'")
        with self.assertRaisesRegex(cp.Refusal, "authenticated binding differs"):
            self.read()
        self.db.execute("UPDATE public.integration_credentials SET target = ?", (PLATFORM_TARGET,))
        self.db.execute("UPDATE public.inference_route_registrations SET generation = 2, route_revision = 'review-2', evidence_sha256 = ?",
                        ("b" * 64,))
        # A later registration must not invalidate an envelope from the original generation.
        self.assertEqual({key.ref for key in self.read()}, {version.ref for version in VERSIONS})
        self.db.execute("UPDATE public.integration_credentials SET target_revision = ?", ("2:" + "b" * 64,))
        with self.assertRaisesRegex(cp.Refusal, "authenticated binding differs"):
            self.read()

    def test_platform_target_revision_requires_native_route_shape_and_evidence(self):
        for value in ("0:" + "a" * 64, "01:" + "a" * 64, "1:" + "A" * 64, "1:" + "b" * 64,
                      "1:short", "2:" + "a" * 64, None):
            with self.subTest(case=type(value).__name__), self.assertRaises(cp.Refusal):
                self.read_changed("UPDATE public.integration_credentials SET target_revision = ?", (value,))
        with self.assertRaises(cp.Refusal):
            self.read_changed("UPDATE public.integration_credentials SET target = 'unregistered'")

    def test_historical_route_receipts_must_agree_within_generation(self):
        for field, value in (("routeRevision", "different-revision"), ("evidenceSHA256", "b" * 64)):
            db = self.database()
            db.execute("UPDATE public.inference_route_registrations SET generation = 3, route_revision = 'review-3', evidence_sha256 = ?",
                       ("c" * 64,))
            receipt = dict(RECEIPT, credentialRevision=NEW.upper(), **{field: value})
            db.execute("INSERT INTO public.inference_credential_commands VALUES (?, ?, ?, 'command', ?)",
                       (NEW, TEAM, GROUP, json.dumps(receipt)))
            with self.subTest(field=field), self.assertRaisesRegex(cp.Refusal, "Conflicting historical inference route evidence"):
                evidence.read_dependencies(lambda: Snapshot(db), SCOPE)
        # Same historical generation with consistent evidence, or distinct generations, are legitimate.
        for generation in (1, 2):
            db = self.database()
            db.execute("UPDATE public.inference_route_registrations SET generation = 3, route_revision = 'review-3', evidence_sha256 = ?",
                       ("c" * 64,))
            receipt = dict(RECEIPT, credentialRevision=NEW.upper(), routeGeneration=generation,
                           routeRevision=f"review-{generation}", evidenceSHA256=("a" if generation == 1 else "b") * 64)
            db.execute("INSERT INTO public.inference_credential_commands VALUES (?, ?, ?, 'command', ?)",
                       (NEW, TEAM, GROUP, json.dumps(receipt)))
            dependencies = evidence.read_dependencies(lambda: Snapshot(db), SCOPE)
            self.assertTrue(evidence.required_keys(dependencies, NOW, VERSIONS, ENVELOPES))

    def test_platform_history_must_agree_with_historical_command_digest(self):
        self.db.execute("UPDATE public.inference_route_registrations SET generation = 2, route_revision = 'review-2', evidence_sha256 = ?",
                        ("b" * 64,))
        self.db.execute("UPDATE public.integration_credentials SET target_revision = ?", ("1:" + "b" * 64,))
        with self.assertRaisesRegex(cp.Refusal, "Conflicting historical inference route evidence"):
            self.read()

    def test_missing_historical_key_or_pin(self):
        for version in VERSIONS:
            with self.subTest(version=version.ref.version_id), self.assertRaises(cp.Refusal):
                self.read(tuple(replace(v, pinned=False) if v == version else v for v in VERSIONS))
        for index in (0, 1):
            for identity in VERSIONS[index].identities:
                if identity.key_id != "unused":
                    version = VERSIONS[index]
                    changed = replace(version, identities=tuple(i for i in version.identities if i != identity))
                    with self.subTest(key=identity.key_id), self.assertRaises(cp.Refusal):
                        self.read(tuple(changed if v == version else v for v in VERSIONS))

    def test_rotation_requires_one_immutable_keyring_arn(self):
        old = replace(SOURCE, identities=SOURCE.identities[:1])
        new = replace(SOURCE, identities=SOURCE.identities[1:], ref=replace(SOURCE.ref, version_id=NEW))
        bindings = self.read((old, new, *VERSIONS[1:]))
        self.assertIn(cp.RequiredKey("source-identity", "wrap-old", old.ref), bindings)
        self.assertIn(cp.RequiredKey("source-identity", "wrap-new", new.ref), bindings)
        recreated = replace(new, ref=replace(new.ref, secret_id=new.ref.secret_id[:-6] + "Ab1235"))
        with self.assertRaisesRegex(cp.Refusal, "Changed keyring ARN"):
            self.read((old, recreated, *VERSIONS[1:]))

    def test_missing_ambiguous_or_changed_evidence(self):
        for versions in (VERSIONS[:-1], VERSIONS + (replace(SOURCE, ref=replace(SOURCE.ref, version_id=OLD)),),
                         (replace(SOURCE, scope=OTHER), *VERSIONS[1:]),
                         (replace(SOURCE, ref=replace(SOURCE.ref, version_id="AWSCURRENT")), *VERSIONS[1:]),
                         (*VERSIONS[:-1], replace(PLATFORM_NEW, ref=replace(PLATFORM_NEW.ref, version_id=NEW)))):
            with self.assertRaises(cp.Refusal):
                self.read(versions)
        for observations in (ENVELOPES[:-1], ENVELOPES + ENVELOPES[:1],
                             (replace(ENVELOPES[0], scope=OTHER), *ENVELOPES[1:]),
                             (replace(ENVELOPES[0], key_id="absent"), *ENVELOPES[1:])):
            with self.assertRaises(cp.Refusal):
                self.read(envelopes=observations)

    def test_manifest_and_retention_agree_on_exact_versions(self):
        deps = evidence.read_dependencies(lambda: self.connection, SCOPE)
        required = evidence.required_keys(deps, NOW, VERSIONS, ENVELOPES)
        fixture = Fixture()
        inventory = fixture.with_manifest(required_keys=required)
        inventory = replace(inventory, keys=inventory.keys + VERSIONS)
        self.assertEqual(cp.validate_inventory(inventory, POLICY), ("new", "old"))
        manifest = inventory.checkpoints[0].manifest
        evidence.verify_manifest_keys(manifest, deps, NOW, VERSIONS, ENVELOPES)
        moved = replace(required[0], ref=replace(required[0].ref, version_id=OLD))
        for changed in (replace(manifest, scope=OTHER), replace(manifest, required_keys=required[1:]),
                        replace(manifest, required_keys=(moved, *required[1:])),
                        replace(manifest, required_keys=required + fixture.points[0].manifest.required_keys)):
            with self.assertRaises(cp.Refusal):
                evidence.verify_manifest_keys(changed, deps, NOW, VERSIONS, ENVELOPES)

    def test_definitively_unsent_writes_do_not_invent_versions(self):
        self.db.execute("""INSERT INTO public.inference_credential_versions
                           VALUES (?, ?, 'not-sent', ?, ?, NULL, NULL)""",
                        (GEN, TEAM, "aws-secrets-manager/us-west-2/" + TEAM_NAME, TEAM_NEW.ref.secret_id))
        self.db.execute("""INSERT INTO public.integration_credential_versions
                           VALUES (?, ?, 'aborted', ?, NULL, NULL, 'rotation.v2')""",
                        (ENV, PLATFORM, "aws-secrets-manager/us-west-2/" + PLATFORM_NAME))
        self.assertEqual({key.ref for key in self.read()}, {version.ref for version in VERSIONS})

    def read_changed(self, statement, params=()):
        db = self.database()
        db.execute(statement, params)
        deps = evidence.read_dependencies(lambda: Snapshot(db), SCOPE)
        evidence.required_keys(deps, NOW, VERSIONS, ENVELOPES)

    def test_changed_database_evidence(self):
        for statement in (
            "UPDATE public.recovery_environment SET generation = 'other'",
            "DELETE FROM public.source_identity_keys",
            "DELETE FROM public.source_identity_key_envelopes WHERE sequence = 1",
            "UPDATE public.source_bindings SET key_id = 4",
            "UPDATE public.inference_credential_commands SET receipt = NULL",
            "UPDATE public.inference_credential_commands SET revision_id = 'missing'",
            "UPDATE public.integration_credential_versions SET secret_arn = replace(secret_arn, 'Ab1234', 'Ab1235')",
            "UPDATE public.integration_credential_versions SET secret_version = 'AWSCURRENT'",
            "UPDATE public.inference_credential_versions SET aws_secret_arn = NULL",
            "UPDATE public.inference_credential_versions SET secret_version = 1",
            "UPDATE public.inference_connections SET group_id = id",
        ):
            with self.subTest(statement=statement), self.assertRaises(cp.Refusal):
                self.read_changed(statement)

    def test_in_flight_states(self):
        for table in ("inference_credential_versions", "integration_credential_versions"):
            for state in ("dispatching", "uncertain", "confirmed", "unknown"):
                with self.subTest(table=table, state=state), self.assertRaises(cp.Refusal):
                    self.read_changed(f"UPDATE public.{table} SET state = ?", (state,))

    def test_snapshot_refusals_and_sanitized_errors(self):
        with patch.object(evidence, "_MAX_ROWS", 1), self.assertRaises(cp.Refusal):
            self.read()
        self.connection.settings["transaction_read_only"] = "off"
        with self.assertRaises(cp.Refusal):
            self.read()
        with self.assertRaises(cp.Refusal) as error:
            evidence.read_dependencies(lambda: 1 / 0, SCOPE)
        self.assertEqual(str(error.exception), "Could not read recovered key dependencies")
