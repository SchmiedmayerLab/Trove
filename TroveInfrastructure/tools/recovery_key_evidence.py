# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Derive AWS checkpoint dependencies from the isolated recovered Trove database.

The caller supplies independently verified keyring membership, immutable version
pins and envelope key IDs independently observed at each exact credential version.
For platform envelopes the observation must include the binding verified by native
authenticated decryption. Database request tags authenticate retries and cannot
establish the envelope's key ID.
This module does no secret reads, decryption, pin management or activation.
"""

from __future__ import annotations

from contextlib import closing
from dataclasses import dataclass
from datetime import datetime
import json
import math
import re

import recovery_checkpoint as cp
import recovery_inventory as inventory


_MAX_ROWS = 10_000
_REQUIRE = cp._require
_ARN = re.compile(r"arn:aws:secretsmanager:([a-z0-9-]{1,96}):([0-9]{12}):secret:([a-z0-9-]{1,96})-[A-Za-z0-9]{6}")
_SOURCE_ID = re.compile(r"[A-Za-z0-9_-]{1,64}")


@dataclass(frozen=True)
class PlatformCredentialBinding:
    """PlatformCredentialRotation.Binding for inference/questionnaire-authoring.

    Ref.version_id supplies the version UUID and CredentialEnvelope.key_id the
    encryption key ID for the native authenticated-data binding.
    """

    credential_id: str
    target: str
    target_revision: str
    resource: str


@dataclass(frozen=True)
class CredentialEnvelope:
    scope: cp.Scope
    ref: cp.KeyRef
    key_id: str
    platform_binding: PlatformCredentialBinding | None = None


@dataclass(frozen=True)
class CredentialDependency:
    key: cp.RequiredKey
    platform_binding: PlatformCredentialBinding | None = None


# Include every wrap, even for revoked sources. A missing chain or a gap must
# not silently reduce the key set. No sealed bytes or request proofs leave SQL.
_SOURCES = """
    WITH wraps AS (
        SELECT b.id AS owner, e.encryption_key_id, e.version, e.sequence,
               row_number() OVER (PARTITION BY e.source_id ORDER BY e.sequence) AS wrap_index
        FROM public.source_bindings b FULL JOIN public.source_identity_keys k
          ON b.id = k.source_id AND b.participant_id = k.participant_id
         AND b.key_id = k.key_id AND b.key_epoch = k.epoch AND b.identifier_root = k.identifier_root
         AND k.repository_system = b.identifier_root || '/repository' AND k.repository_value = b.repository_kind
         AND b.repository_kind IN ('healthkit', 'sensorkit', 'withings', 'oura', 'google-health-api', 'questionnaire-response')
        FULL JOIN public.source_identity_key_envelopes e
          ON k.source_id = e.source_id
    )
    SELECT DISTINCT CASE WHEN owner IS NOT NULL AND version = 1 AND sequence = wrap_index
                         THEN encryption_key_id END AS key_id FROM wraps
"""

# Decode bounded, masked Metadata inside the snapshot. Retain key IDs and route evidence.
_COMMANDS = f"""
    WITH commands AS (
        SELECT key_id, connection_id, revision_id, group_id, receipt
        FROM public.inference_credential_commands LIMIT {_MAX_ROWS + 1}
    )
    SELECT c.key_id, CAST(c.connection_id AS TEXT), CAST(c.revision_id AS TEXT),
           i.route_id, i.label, r.generation, r.route_revision, r.evidence_sha256,
           CASE WHEN i.group_id = c.group_id AND v.state IN ('active', 'retired')
                     AND length(c.receipt) BETWEEN 1 AND 16384
                     AND sum(length(c.receipt)) OVER () <= 4194304 THEN c.receipt END AS metadata
    FROM commands c
    LEFT JOIN public.inference_connections i ON i.id = c.connection_id
    LEFT JOIN public.inference_route_registrations r ON r.route_id = i.route_id
    LEFT JOIN public.inference_credential_versions v
      ON v.id = c.revision_id AND v.connection_id = c.connection_id
"""

_RECEIPT = {"id", "routeID", "label", "status", "credentialRevision", "routeGeneration", "routeRevision", "evidenceSHA256"}
_APPROVAL = {"id", "route_generation", "route_revision", "evidence_sha256", "valid_from", "valid_until"}
_INVALID = "Invalid or unresolved inference command receipt"


def _route_text(value, maximum):
    return (type(value) is str and 1 <= len(value.encode()) <= maximum
            and not re.search(r"[\x00-\x1f\x7f-\x9f]", value))


def _remember_route(routes, route, generation, revision, digest):
    previous_revision, previous_digest = routes.get((route, generation), (None, digest))
    _REQUIRE(previous_digest == digest and
             (revision is None or previous_revision is None or previous_revision == revision),
             "Conflicting historical inference route evidence")
    routes[(route, generation)] = (revision if revision is not None else previous_revision, digest)


def _command_key(row, routes):
    key, connection, revision, route, label, current, current_revision, current_digest, raw = row
    _REQUIRE(type(raw) is str and 1 <= len(raw) <= 16384, _INVALID)
    try:
        data = json.loads(raw, object_pairs_hook=inventory._json_members, parse_constant=inventory._invalid_constant)
    except (ValueError, RecursionError):
        raise cp.Refusal(_INVALID) from None
    _REQUIRE(type(data) is dict and _RECEIPT <= data.keys() <= _RECEIPT | {"lastFour", "approval"}, _INVALID)
    _REQUIRE(_uuid(connection) and _uuid(revision)
             and type(data["id"]) is str and data["id"].lower() == connection
             and type(data["credentialRevision"]) is str and data["credentialRevision"].lower() == revision
             and _route_text(route, 120) and data["routeID"] == route
             and type(label) is str and data["label"] == label and 1 <= len(label.encode()) <= 120
             and data["status"] in ("awaitingApproval", "ready", "unavailable"), _INVALID)
    generation, reviewed, digest = data["routeGeneration"], data["routeRevision"], data["evidenceSHA256"]
    # Registration advances in place. A retry retains its historical route binding.
    _REQUIRE(type(generation) is int and type(current) is int and 1 <= generation <= current < 2**63
             and _route_text(reviewed, 128) and type(digest) is str and re.fullmatch("[0-9a-f]{64}", digest)
             and (generation < current or (reviewed == current_revision and digest == current_digest)), _INVALID)
    if "lastFour" in data:
        _REQUIRE(type(data["lastFour"]) is str and re.fullmatch(r"[!-~]{4}", data["lastFour"]), _INVALID)
    if "approval" in data:
        approval = data["approval"]
        _REQUIRE(type(approval) is dict and approval.keys() == _APPROVAL
                 and type(approval["id"]) is str and _uuid(approval["id"].lower())
                 and type(approval["route_generation"]) is int and approval["route_generation"] == generation
                 and approval["route_revision"] == reviewed and approval["evidence_sha256"] == digest
                 and all(type(approval[k]) in (int, float) and math.isfinite(approval[k]) for k in ("valid_from", "valid_until"))
                 and approval["valid_from"] < approval["valid_until"], _INVALID)
    if data["status"] != "unavailable":
        _REQUIRE((data["status"] == "ready") == ("approval" in data), _INVALID)
    _remember_route(routes, route, generation, reviewed, digest)
    return key


# Team writes can exist without a command. Keep retired and orphaned versions,
# including those of disabled connections and revoked platform credentials.
_CREDENTIALS = """
    SELECT 'inference-credential', CAST(v.id AS TEXT), CAST(v.connection_id AS TEXT), v.state,
           v.secret_resource, v.aws_secret_arn, v.aws_secret_version, NULL,
           v.secret_version IS NULL AND c.id IS NOT NULL, CAST(c.group_id AS TEXT),
           NULL AS target, NULL AS target_revision, NULL AS route_generation, NULL AS route_digest
    FROM public.inference_credential_versions v
    LEFT JOIN public.inference_connections c ON c.id = v.connection_id
    UNION ALL
    SELECT 'platform-credential', CAST(v.id AS TEXT), CAST(v.credential_id AS TEXT), v.state,
           v.secret_resource, v.secret_arn, v.secret_version, v.key_id,
           c.owner_group_id IS NULL AND c.adapter = 'inference' AND c.operation = 'questionnaire-authoring', NULL,
           c.target, c.target_revision, r.generation, r.evidence_sha256
    FROM public.integration_credential_versions v
    LEFT JOIN public.integration_credentials c ON c.id = v.credential_id
    LEFT JOIN public.inference_route_registrations r ON r.route_id = c.target
"""


_SETTINGS = (
    "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY",
    "SET LOCAL transaction_timeout = '60s'",
    "SET LOCAL statement_timeout = '15s'",
    "SET LOCAL lock_timeout = '2s'",
    "SET LOCAL idle_in_transaction_session_timeout = '15s'",
    "SET LOCAL search_path = pg_catalog",
    "SET LOCAL row_security = off",
)
_SCOPE = """
    SELECT CAST(environment_id AS TEXT), CAST(generation AS TEXT),
           current_setting('transaction_isolation'), current_setting('transaction_read_only')
    FROM public.recovery_environment LIMIT 2
"""


def _rows(cursor, query):
    cursor.execute(query + f" LIMIT {_MAX_ROWS + 1}")
    rows = cursor.fetchall()
    _REQUIRE(len(rows) <= _MAX_ROWS, "Recovery key evidence limit exceeded")
    return rows


def _snapshot(connect, scope):
    # A dedicated, fresh PostgreSQL DB-API connection with implicit BEGIN.
    try:
        with closing(connect()) as db, closing(db.cursor()) as cursor:
            _REQUIRE(db.autocommit is False, "Expected a dedicated transactional connection")
            for statement in _SETTINGS:
                cursor.execute(statement)
            cursor.execute(_SCOPE)
            _REQUIRE(cursor.fetchall() == [(scope.environment, scope.generation, "repeatable read", "on")],
                     "Wrong recovery environment, generation or snapshot")
            routes = {}
            command_keys = {_command_key(row, routes) for row in _rows(cursor, _COMMANDS)}
            result = _rows(cursor, _SOURCES), command_keys, _rows(cursor, _CREDENTIALS), routes
            db.rollback()
            return result
    except cp.Refusal:
        raise
    except Exception:
        raise cp.Refusal("Could not read recovered key dependencies") from None


def _identity(purpose, key_id):
    cp._key_identity(purpose, key_id)
    if purpose == "source-identity":
        _REQUIRE(_SOURCE_ID.fullmatch(key_id), "Invalid source identity key ID")
    else:
        _REQUIRE(purpose == "inference" and len(key_id.encode()) <= 64, "Invalid inference key ID")
    return cp.KeyIdentity(purpose, key_id)


def _uuid(value):
    return type(value) is str and re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", value)


def _platform_binding(owner, resource, target, target_revision, current, current_digest, routes):
    _REQUIRE(_route_text(target, 120) and type(target_revision) is str, "Invalid platform credential target")
    reviewed = re.fullmatch(r"([1-9][0-9]{0,18}):([0-9a-f]{64})", target_revision)
    _REQUIRE(reviewed is not None, "Invalid platform credential target revision")
    generation, digest = int(reviewed[1]), reviewed[2]
    _REQUIRE(type(current) is int and 1 <= generation <= current < 2**63 and
             (generation < current or digest == current_digest), "Invalid platform credential route evidence")
    _remember_route(routes, target, generation, None, digest)
    return PlatformCredentialBinding(owner, target, target_revision, resource)


def _credential_refs(rows, identities, routes):
    required = {}
    owners = {}
    for row in rows:
        (purpose, revision, owner, state, resource, arn, version, tag, supported, group,
         target, target_revision, current, current_digest) = row
        binding = None
        _REQUIRE(supported and _uuid(owner) and _uuid(revision), "Unsupported managed credential")
        if purpose == "platform-credential":
            suffix = f"-platform-{owner}"
            binding = _platform_binding(owner, resource, target, target_revision, current, current_digest, routes)
            identities.add(_identity("inference", tag))
            if state == "aborted":
                _REQUIRE(arn is None and version is None, "Unexpected aborted credential version")
                continue
        else:
            _REQUIRE(_uuid(group), "Missing inference connection owner")
            suffix = f"-team-{group}-{owner}"
            if state == "not-sent":
                _REQUIRE(version is None, "Unexpected unsent credential version")
                continue
        _REQUIRE(state in ("active", "retired", "orphan"), "Unresolved credential write")
        match = _ARN.fullmatch(arn) if type(arn) is str else None
        _REQUIRE(match and resource == f"aws-secrets-manager/{match[1]}/{match[3]}"
                 and match[3].endswith(suffix) and not match[3].startswith("-") and version == revision,
                 "Invalid immutable credential reference")
        _REQUIRE(owners.setdefault((purpose, owner), arn) == arn, "Changed credential custody")
        ref = cp.KeyRef(arn, version)
        _REQUIRE(ref not in required, "Duplicate managed credential")
        required[ref] = CredentialDependency(cp.RequiredKey(purpose, revision, ref), binding)
    return required


@dataclass(frozen=True)
class KeyDependencies:
    scope: cp.Scope
    ring_keys: frozenset[cp.KeyIdentity]
    credentials: tuple[CredentialDependency, ...]


def read_dependencies(connect, scope: cp.Scope) -> KeyDependencies:
    """Collect database evidence once, before requesting independent readback of exact secret versions."""
    cp._scope(scope, scope)
    sources, commands, credentials, routes = _snapshot(connect, scope)
    identities = {_identity("source-identity", value) for value, in sources}
    identities.update(_identity("inference", value) for value in commands)
    managed = _credential_refs(credentials, identities, routes)
    return KeyDependencies(scope, frozenset(identities), tuple(managed[ref] for ref in sorted(managed)))


def required_keys(dependencies: KeyDependencies, observed_at: datetime, versions: tuple[cp.KeyVersion, ...],
                  envelopes: tuple[CredentialEnvelope, ...]) -> tuple[cp.RequiredKey, ...]:
    """Bind one recovered cut to independently verified, cut-specific version evidence."""
    scope = dependencies.scope
    keys = cp.validate_key_versions(versions, scope, observed_at)
    observed = cp._unique(envelopes, CredentialEnvelope, lambda item: item.ref)
    managed = cp._unique(dependencies.credentials, CredentialDependency, lambda item: item.key.ref)
    _REQUIRE(managed.keys() == observed.keys(), "Credential envelope inventory differs from recovery cut")
    identities = set(dependencies.ring_keys)
    for ref, credential in managed.items():
        cp._scope(observed[ref].scope, scope)
        identities.add(_identity("inference", observed[ref].key_id))
        binding = credential.platform_binding
        _REQUIRE((type(binding) is PlatformCredentialBinding if credential.key.purpose == "platform-credential" else binding is None)
                 and observed[ref].platform_binding == binding,
                 "Platform credential authenticated binding differs from recovery cut")
        identity = cp.KeyIdentity(credential.key.purpose, credential.key.key_id)
        _REQUIRE(ref in keys and keys[ref].identities == (identity,), "Missing or conflicting credential version")
        identities.add(identity)

    bindings = {}
    ring_arns = {}
    for ref, version in keys.items():
        for identity in version.identities:
            if identity not in identities:
                continue
            if ref not in managed:
                match = _ARN.fullmatch(ref.secret_id)
                _REQUIRE(match and match[3] == identity.purpose + "-keyring"
                         and re.fullmatch(r"[A-Za-z0-9_-]{32,64}", ref.version_id), "Invalid keyring version")
                _REQUIRE(ring_arns.setdefault(identity.purpose, ref.secret_id) == ref.secret_id,
                         "Changed keyring ARN within dataset generation")
            _REQUIRE(identity not in bindings, "Ambiguous retained key versions")
            _REQUIRE(version.pinned, "Missing retention pin")
            bindings[identity] = ref
    _REQUIRE(identities == bindings.keys(), "Missing historical encryption key")
    return tuple(cp.RequiredKey(item.purpose, item.key_id, bindings[item])
                 for item in sorted(bindings, key=lambda item: (item.purpose, item.key_id)))


def verify_manifest_keys(manifest: cp.Manifest, dependencies: KeyDependencies, observed_at: datetime,
                         versions: tuple[cp.KeyVersion, ...], envelopes: tuple[CredentialEnvelope, ...]) -> None:
    """Compare the complete derived set with a separately authenticated checkpoint manifest."""
    cp._scope(manifest.scope, dependencies.scope)
    actual = required_keys(dependencies, observed_at, versions, envelopes)
    expected = cp._unique(manifest.required_keys, cp.RequiredKey)
    _REQUIRE(expected.keys() == set(actual), "Manifest key dependencies differ from recovery cut")
