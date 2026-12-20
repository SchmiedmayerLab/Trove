# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Collect retained StoredArtifact evidence from a fenced recovered database.

The SQL callback must target the independently identified recovered database.
Version bindings must come from the selected generation's checkpoint evidence.
Neither a matching payload nor this module establishes an activation authority.
"""

from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import re
from uuid import UUID

import recovery_checkpoint as checkpoint
from recovery_inventory import BackupInventory, VersionObservation, _invalid_constant, _json_members
from recovery_readback import exact_version_stream, CHUNK


_require = checkpoint._require
MAX_SNAPSHOT_ROWS = 10_000
MAX_SNAPSHOT_BYTES = 9 * 1024**2  # SQL reserves 8 MiB for rows plus JSON envelope.
# Match ArtifactReference.Purpose and StoredArtifact.reference() in the server.
PURPOSES = {
    "consent": ("consents", "application/pdf", 10 * 1024**2),
    "publication": ("publications", "application/zip", 50 * 1024**2),
    "recording": ("recordings", "application/octet-stream", 2**31 - 1),
    "taskResponse": ("task-responses", "application/fhir+json", 16 * 1024**2),
}


@dataclass(frozen=True)
class RetainedArtifact:
    logical_key: str
    owner: str
    content: checkpoint.Content


@dataclass(frozen=True)
class BackupTarget:
    scope: checkpoint.Scope
    environment: str
    account: str
    region: str
    bucket: str


@dataclass(frozen=True)
class VersionBinding:
    scope: checkpoint.Scope
    logical_key: str
    owner: str
    ref: checkpoint.ObjectRef


def _uuid(value):
    _require(type(value) is str, "Missing artifact ownership identity")
    try:
        identifier = UUID(value)
    except ValueError:
        raise checkpoint.Refusal("Invalid artifact ownership identity") from None
    _require(str(identifier) == value, "Noncanonical artifact ownership identity")
    return value


def collect(sql) -> tuple[RetainedArtifact, ...]:
    """Execute the single read-only snapshot query, then reconcile both directions."""
    try:
        raw = sql(Path(__file__).with_name("recovery_artifacts.sql").read_text())
        _require(type(raw) is str and len(raw.encode("utf-8")) <= MAX_SNAPSHOT_BYTES,
                 "Recovered artifact snapshot exceeds byte limit")
        snapshot = json.loads(raw, object_pairs_hook=_json_members, parse_constant=_invalid_constant)
        return retained_closure(snapshot)
    except checkpoint.Refusal:
        raise
    except Exception:
        raise checkpoint.Refusal("Could not collect recovered artifact evidence") from None


def retained_closure(snapshot) -> tuple[RetainedArtifact, ...]:
    _require(snapshot != {"limit_exceeded": True}, "Recovered artifact snapshot exceeds SQL limits")
    _require(type(snapshot) is dict and set(snapshot) == {"registry", "references", "completed_exports"}
             and type(snapshot["registry"]) is list and type(snapshot["references"]) is list,
             "Incomplete recovered artifact snapshot")
    _require(len(snapshot["registry"]) <= MAX_SNAPSHOT_ROWS
             and len(snapshot["references"]) <= MAX_SNAPSHOT_ROWS, "Recovered artifact snapshot exceeds row limit")
    _require(type(snapshot["completed_exports"]) is int and snapshot["completed_exports"] == 0,
             "Completed study export closure is unsupported")
    registry = {}
    required = {}
    for row in snapshot["registry"]:
        identifier, owner = _uuid(row["id"]), _uuid(row["owner_id"])
        _require(identifier not in registry, "Duplicate artifact registry identity")
        purpose, state = row["purpose"], row["state"]
        _require(purpose in PURPOSES and state in ("staging", "ready", "retained", "discarding"),
                 "Unknown artifact purpose or state")
        directory, content_type, maximum = PURPOSES[purpose]
        study, group, participant, source = (row[name] for name in
            ("study_id", "group_id", "participant_id", "source_binding_id"))
        if purpose == "recording":
            _require(study is None and group is None and _uuid(participant) == owner,
                     "Invalid recording ownership")
            _uuid(source)
        else:
            _uuid(study)
            if group is not None:
                _uuid(group)
            _require(participant is None and source is None, "Invalid study artifact ownership")
        size, sha = row["byte_count"], row["digest"]
        _require(type(size) is int and 0 < size <= maximum and type(sha) is str
                 and re.fullmatch(r"[0-9a-f]{64}", sha) is not None, "Invalid artifact content identity")
        content = checkpoint.Content(size, "sha256:" + sha, content_type, ())
        checkpoint._content(content)
        # Foundation UUID.uuidString uses uppercase. Object keys are case sensitive.
        key = f"artifacts/{directory}/{owner.upper()}/{identifier.upper()}"
        registry[identifier] = (row, RetainedArtifact(key, owner, content))
        if state == "retained":
            _require(row["cleanup_after"] is None and row["last_deleted_at"] is None,
                     "Retained artifact has discard evidence")
            required[identifier] = registry[identifier][1]

    referenced = set()
    for binding in snapshot["references"]:
        identifier = _uuid(binding["artifact_id"])
        _require(identifier in required and binding["valid"] is True,
                 "Dangling or non-retained accepted artifact reference")
        row, artifact = registry[identifier]
        _require(identifier not in referenced or row["purpose"] == "recording",
                 "Duplicate accepted non-recording artifact reference")
        _require(all(binding[name] == row[name] for name in
                     ("owner_id", "purpose", "study_id", "group_id", "participant_id", "source_binding_id", "digest")),
                 "Accepted artifact ownership or digest mismatch")
        _require(binding["key"] == (artifact.logical_key if row["purpose"] in ("consent", "publication") else None),
                 "Accepted artifact locator mismatch")
        expected_size = artifact.content.size if row["purpose"] == "recording" else None
        _require(binding["byte_count"] == expected_size, "Accepted artifact length mismatch")
        referenced.add(identifier)
    _require(referenced == set(required), "Retained artifact has no accepted owner reference")
    return tuple(sorted(required.values(), key=lambda artifact: artifact.logical_key))


def verify_backup_versions(required: tuple[RetainedArtifact, ...], recovered_scope: checkpoint.Scope,
                           target: BackupTarget, bindings: tuple[VersionBinding, ...], inventory: BackupInventory, client
                           ) -> tuple[checkpoint.Artifact, ...]:
    """Read only explicitly bound immutable versions; never select the current version by listing."""
    checkpoint._scope(target.scope, recovered_scope)
    _require((inventory.environment, inventory.account, inventory.region, inventory.bucket) ==
             (target.environment, target.account, target.region, target.bucket),
             "Artifact backup inventory target mismatch")
    _require(re.fullmatch(r"[0-9]{12}", inventory.account) is not None
             and inventory.bucket.startswith(f"trove-{inventory.environment}-backups-"),
             "Invalid artifact backup inventory target")
    expected = checkpoint._unique(required, RetainedArtifact, lambda item: item.logical_key)
    selected = checkpoint._unique(bindings, VersionBinding, lambda item: item.logical_key)
    _require(set(selected) == set(expected), "Version bindings do not match retained artifact closure")
    versions = checkpoint._unique(inventory.versions, VersionObservation, lambda row: row.ref)
    result = []
    for key, artifact in sorted(expected.items()):
        binding = selected[key]
        checkpoint._scope(binding.scope, target.scope)
        checkpoint._object_ref(binding.ref)
        _require(binding.owner == artifact.owner and binding.ref.bucket == inventory.bucket
                 and binding.ref.key == "artifacts/" + key, "Artifact version ownership or locator mismatch")
        row = versions.get(binding.ref)
        _require(row is not None and row.delete_marker is False and row.size == artifact.content.size,
                 "Required immutable artifact version is missing or has the wrong size")
        with exact_version_stream(client, inventory.account, row) as (body, content_type, metadata):
            _require(content_type == artifact.content.content_type and metadata == artifact.content.metadata,
                     "Artifact content metadata mismatch")
            sha = hashlib.sha256()
            stored = 0
            while True:
                part = body.read(min(CHUNK, artifact.content.size - stored + 1))
                _require(type(part) is bytes and len(part) <= CHUNK, "Invalid artifact stream chunk")
                if not part:
                    break
                stored += len(part)
                _require(stored <= artifact.content.size, "Artifact exceeds expected length")
                sha.update(part)
            _require(stored == artifact.content.size and "sha256:" + sha.hexdigest() == artifact.content.sha256,
                     "Artifact payload does not match recovered database")
        result.append(checkpoint.Artifact(key, artifact.owner, binding.ref, artifact.content))
    return tuple(result)
