# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Offline recovery point validation and retention planning.

Inputs are immutable, typed observations from a trusted inventory producer. The
module performs no I/O. The producer must independently establish complete
pagination, immutable version identities and readback, normalized archive
positions, the exact recovered artifact and key closure, and independent paired
database target, journal and realm observations. It must classify active archive
continuity (including predecessor server names) and represent roots from outside
the scoped generation as holds on its shared physical versions. This module cannot discover omitted
roots or parse PostgreSQL WAL or Barman catalogs.

The final manifest embeds the artifact and key inventories and binds an exact
digest of each required database inventory. Its canonical bytes must match the
observed final object version. validate_inventory checks all published points;
plan_pruning applies one bounded retention policy. Policy changes and disposable
generation retirement require separate accounting.

A plan distinguishes usable points from expired but retained points. The
manifest retirement list precedes dependency deletion; after any partial change,
reconcile the catalog and plan again. Delete markers and latest versions hiding
older versions are protected. A key pin becomes a candidate only in a later
object-stable plan with independent residual-copy evidence. The plan contains
no storage operations; verify_plan compares it with a fresh observation under
the caller's exclusion. The caller remains responsible for that exclusion,
publication, execution, key pin management, restoration and scheduling.
"""

from __future__ import annotations

from dataclasses import dataclass, fields, is_dataclass, replace
from datetime import datetime, timedelta, timezone
import hashlib
import json
import re
from typing import Literal
from uuid import UUID


DATABASES = ("trove", "keycloak")
IMAGES = ("server", "web", "fhir-validator", "document-extractor")
ARCHIVE_KINDS = ("base", "wal", "history")


class Refusal(ValueError):
    """Incomplete or inconsistent evidence; no plan can be issued."""


@dataclass(frozen=True)
class Scope:
    environment: str
    generation: str


@dataclass(frozen=True)
class RetentionPolicy:
    window_days: int

    @classmethod
    def from_recovery_policy(cls, policy: dict) -> RetentionPolicy:
        """Read the applied recovery_policy output without inferring a legacy window."""
        _require(type(policy) is dict and set(policy) == {"mode", "window_days"} and policy["mode"] == "bounded",
                 "Retention planning requires an explicit bounded recovery policy")
        _integer(policy["window_days"], 1, 999999999)
        return cls(policy["window_days"])


@dataclass(frozen=True, order=True)
class ObjectRef:
    bucket: str
    key: str
    version_id: str


@dataclass(frozen=True, order=True)
class KeyRef:
    secret_id: str
    version_id: str


@dataclass(frozen=True)
class Metadata:
    name: str
    value: str


@dataclass(frozen=True)
class Content:
    size: int
    sha256: str
    content_type: str
    metadata: tuple[Metadata, ...]


@dataclass(frozen=True)
class ObjectVersion:
    scope: Scope
    ref: ObjectRef
    kind: Literal["base", "wal", "history", "artifact", "manifest", "marker"]
    owner: str  # Archive server, artifact owner or checkpoint attempt, respectively.
    logical_key: str | None  # Required only for artifacts.
    content: Content | None  # Delete markers have no content.
    created_at: datetime
    latest: bool
    active: bool


@dataclass(frozen=True)
class KeyIdentity:
    purpose: Literal["source-identity", "inference", "platform-credential", "inference-credential"]
    key_id: str


@dataclass(frozen=True)
class KeyVersion:
    scope: Scope
    ref: KeyRef
    created_at: datetime
    identities: tuple[KeyIdentity, ...]
    active: bool
    pinned: bool
    # Separate lineage/copy accounting must establish that releasing this pin
    # cannot strand residual data, including snapshots and other generations.
    retirement_ready: bool


@dataclass(frozen=True)
class TimelineHistory:
    timeline: int
    parent: int
    fork_lsn: int
    ref: ObjectRef


@dataclass(frozen=True)
class BaseBackup:
    base_id: str
    timeline: int
    start_lsn: int
    end_lsn: int
    completed_at: datetime
    complete: bool
    files: tuple[ObjectRef, ...]


@dataclass(frozen=True)
class WalSegment:
    timeline: int
    number: int  # LSN divided by the archive's WAL segment size.
    ref: ObjectRef


@dataclass(frozen=True)
class Archive:
    scope: Scope
    database: Literal["trove", "keycloak"]
    system_identifier: int
    server_name: str
    wal_segment_size: int
    active: bool
    histories: tuple[TimelineHistory, ...]
    bases: tuple[BaseBackup, ...]
    wal: tuple[WalSegment, ...]


@dataclass(frozen=True)
class DatabaseTarget:
    database: Literal["trove", "keycloak"]
    system_identifier: int
    archive_server: str
    base_id: str
    timeline: int
    restore_name: str
    target_lsn: int
    schema_version: str
    postgres_version: str
    timescale_version: str | None


@dataclass(frozen=True)
class DatabaseCheckpoint:
    target: DatabaseTarget
    inventory_digest: str


@dataclass(frozen=True)
class PairedTargetObservation:
    """Both database marks observed independently of the published manifest."""

    scope: Scope
    attempt: str
    writer_epoch: int
    cut: datetime
    trove: DatabaseTarget
    keycloak: DatabaseTarget


@dataclass(frozen=True)
class Artifact:
    logical_key: str
    owner: str
    ref: ObjectRef
    content: Content


@dataclass(frozen=True)
class RequiredKey:
    purpose: Literal["source-identity", "inference", "platform-credential", "inference-credential"]
    key_id: str
    ref: KeyRef


@dataclass(frozen=True)
class ImageDigest:
    component: str
    digest: str


@dataclass(frozen=True)
class JournalReceipt:
    sequence: int
    writer_epoch: int
    reservation_digest: str
    result_digest: str


@dataclass(frozen=True)
class RealmObservation:
    attempt: str
    writer_epoch: int
    watermark: int
    revision: int


@dataclass(frozen=True)
class JournalInventory:
    scope: Scope
    genesis_digest: str
    reserved_through: int
    receipts: tuple[JournalReceipt, ...]
    realm_authority_revision: int
    checkpoint_realms: tuple[RealmObservation, ...]


@dataclass(frozen=True)
class JournalCheckpoint:
    genesis_digest: str
    watermark: int
    reserved_through: int
    receipt_digest: str
    realm_authority_revision: int


@dataclass(frozen=True)
class Manifest:
    format_version: int
    scope: Scope
    writer_epoch: int
    attempt: str
    cut: datetime
    expires_at: datetime
    revision: str
    images: tuple[ImageDigest, ...]
    databases: tuple[DatabaseCheckpoint, ...]
    artifacts: tuple[Artifact, ...]
    required_keys: tuple[RequiredKey, ...]
    journal: JournalCheckpoint
    inventories_verified: bool


@dataclass(frozen=True)
class PublishedCheckpoint:
    manifest: Manifest
    ref: ObjectRef  # Exact version of the final, read-back manifest.


@dataclass(frozen=True)
class Hold:
    hold_id: str
    scope: Scope
    kind: Literal["attempt", "restore", "active", "external"]
    attempts: tuple[str, ...]
    objects: tuple[ObjectRef, ...]
    keys: tuple[KeyRef, ...]


@dataclass(frozen=True)
class Inventory:
    scope: Scope
    writer_epoch: int
    observed_at: datetime
    complete: bool  # All pages, current and noncurrent versions, and markers.
    shared_roots_complete: bool  # Includes other users of these buckets/rings via holds.
    objects: tuple[ObjectVersion, ...]
    keys: tuple[KeyVersion, ...]
    archives: tuple[Archive, ...]
    checkpoints: tuple[PublishedCheckpoint, ...]
    paired_targets: tuple[PairedTargetObservation, ...]
    holds: tuple[Hold, ...]
    journal: JournalInventory


@dataclass(frozen=True)
class ObjectDecision:
    ref: ObjectRef
    reason: str


@dataclass(frozen=True)
class KeyDecision:
    ref: KeyRef
    reason: str


@dataclass(frozen=True)
class PruningPlan:
    inventory_digest: str
    policy_digest: str
    observed_at: datetime
    usable_points: tuple[str, ...]
    retained_points: tuple[str, ...]
    retire_manifests: tuple[ObjectDecision, ...]
    delete_versions: tuple[ObjectDecision, ...]
    retained_versions: tuple[ObjectDecision, ...]
    key_pin_candidates: tuple[KeyDecision, ...]
    retained_key_versions: tuple[KeyDecision, ...]


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise Refusal(message)


def _record(value, expected) -> None:
    _require(type(value) is expected, f"Expected {expected.__name__}")


def _text(value: str) -> None:
    _require(type(value) is str and bool(value.strip()) and value == value.strip()
             and all(ord(character) >= 32 and ord(character) != 127 for character in value),
             "Expected a nonempty identifier or text")


def _integer(value: int, minimum: int = 0, maximum: int = 2**64 - 1) -> None:
    _require(type(value) is int and minimum <= value <= maximum, "Integer outside expected range")


def _boolean(value: bool) -> None:
    _require(type(value) is bool, "Expected a boolean observation")


def _time(value: datetime) -> None:
    _require(type(value) is datetime and value.tzinfo is timezone.utc, "Expected an explicit UTC time")


def _digest(value: str) -> None:
    _require(type(value) is str and re.fullmatch(r"sha256:[0-9a-f]{64}", value) is not None
             and value != "sha256:" + "0" * 64, "Invalid SHA-256 digest")


def _scope(value: Scope, expected: Scope) -> None:
    _record(value, Scope)
    for identifier in (value.environment, value.generation):
        try:
            _require(type(identifier) is str and str(UUID(identifier)) == identifier, "Invalid scope UUID")
        except (ValueError, AttributeError):
            raise Refusal("Invalid scope UUID") from None
    _require(value == expected, "Cross-environment or dataset generation reference")


def _unique(values: tuple, expected: type, key=lambda value: value) -> dict:
    _require(type(values) is tuple, "Expected an immutable collection")
    result = {}
    for value in values:
        _record(value, expected)
        try:
            identifier = key(value)
            _require(identifier not in result, "Duplicate or conflicting reference")
            result[identifier] = value
        except (AttributeError, TypeError):
            raise Refusal("Invalid reference identity") from None
    return result


def _canonical(value):
    if is_dataclass(value):
        return {field.name: _canonical(getattr(value, field.name)) for field in fields(value)}
    if type(value) is tuple:
        # All collections are sets of records with explicit identities (receipt
        # sequence and WAL position included). Listing order has no meaning.
        return sorted((_canonical(item) for item in value), key=_json)
    if type(value) is datetime:
        _time(value)
        return value.isoformat()
    _require(value is None or type(value) in (str, bool, int), "Unsupported canonical value")
    return value


def _json(value) -> str:
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True)


def canonical_bytes(value) -> bytes:
    """Canonical serialization for the version-one typed records."""
    return _json(_canonical(value)).encode("ascii")


def digest(value) -> str:
    return "sha256:" + hashlib.sha256(canonical_bytes(value)).hexdigest()


def _object_ref(ref: ObjectRef) -> None:
    _record(ref, ObjectRef)
    for value in (ref.bucket, ref.key, ref.version_id):
        _text(value)
    _require(ref.version_id != "null", "Unversioned object reference")


def _key_ref(ref: KeyRef) -> None:
    _record(ref, KeyRef)
    _text(ref.secret_id)
    _text(ref.version_id)
    _require(ref.version_id not in ("null", "AWSCURRENT", "AWSPREVIOUS", "AWSPENDING"),
             "Missing immutable key version")


def _key_identity(purpose: str, key_id: str) -> None:
    _require(type(purpose) is str and purpose in ("source-identity", "inference", "platform-credential", "inference-credential"),
             "Unknown key purpose")
    _text(key_id)


def _content(content: Content) -> None:
    _record(content, Content)
    _integer(content.size)
    _digest(content.sha256)
    _text(content.content_type)
    for entry in _unique(content.metadata, Metadata, lambda item: item.name).values():
        _text(entry.name)
        _require(entry.name == entry.name.lower() and type(entry.value) is str, "Invalid object metadata")


def _object(objects: dict, ref: ObjectRef, kind: str, owner: str) -> ObjectVersion:
    _object_ref(ref)
    version = objects.get(ref)
    _require(version is not None, "Missing object version")
    _require(version.kind == kind and version.owner == owner, "Object type or ownership mismatch")
    return version


def _timeline(value: int) -> None:
    _integer(value, 1, 2**32 - 1)


def _archive(archive: Archive, objects: dict, scope: Scope, observed_at: datetime) -> set[tuple[str, str]]:
    _scope(archive.scope, scope)
    _require(type(archive.database) is str and archive.database in DATABASES, "Unknown database archive")
    _integer(archive.system_identifier, 1)
    _text(archive.server_name)
    _boolean(archive.active)
    _integer(archive.wal_segment_size, 2**20, 2**30)
    _require(archive.wal_segment_size & (archive.wal_segment_size - 1) == 0, "Invalid WAL segment size")
    histories = _unique(archive.histories, TimelineHistory, lambda item: item.timeline)
    indexes = set()

    def register(ref: ObjectRef, kind: str) -> None:
        _object(objects, ref, kind, archive.server_name)
        logical = (ref.bucket, ref.key)
        _require(logical not in indexes, "Conflicting archive object assignment")
        indexes.add(logical)

    for history in histories.values():
        _timeline(history.timeline)
        _timeline(history.parent)
        _integer(history.fork_lsn, 1)
        _require(history.parent < history.timeline, "Invalid timeline ancestry")
        if history.parent != 1:
            parent = histories.get(history.parent)
            _require(parent is not None, "Missing parent timeline history")
            _integer(parent.fork_lsn, 1)
            _require(parent.fork_lsn < history.fork_lsn, "Non-increasing timeline fork")
        register(history.ref, "history")

    def timeline_start(timeline: int) -> int:
        _timeline(timeline)
        if timeline == 1:
            return 0
        _require(timeline in histories, "Unknown archive timeline")
        return histories[timeline].fork_lsn

    for base in _unique(archive.bases, BaseBackup, lambda item: item.base_id).values():
        _text(base.base_id)
        _integer(base.start_lsn)
        _integer(base.end_lsn)
        _time(base.completed_at)
        _require(base.complete is True and base.completed_at <= observed_at and bool(base.files)
                 and timeline_start(base.timeline) <= base.start_lsn <= base.end_lsn,
                 "Incomplete or invalid base backup")
        for ref in _unique(base.files, ObjectRef):
            register(ref, "base")
    for segment in _unique(archive.wal, WalSegment, lambda item: (item.timeline, item.number)).values():
        _integer(segment.number, 0, (2**64 - 1) // archive.wal_segment_size)
        _require(segment.number >= timeline_start(segment.timeline) // archive.wal_segment_size,
                 "WAL precedes its timeline")
        register(segment.ref, "wal")
    return indexes


def _validate_target(target: DatabaseTarget) -> None:
    _record(target, DatabaseTarget)
    _require(type(target.database) is str and target.database in DATABASES, "Unknown database target")
    _integer(target.system_identifier, 1)
    _text(target.archive_server)
    _text(target.base_id)
    _timeline(target.timeline)
    _text(target.restore_name)
    _integer(target.target_lsn, 1)
    _text(target.schema_version)
    _text(target.postgres_version)
    _require(re.fullmatch(r"[1-9][0-9]*\.[0-9]+(?:\.[0-9]+)?", target.postgres_version) is not None,
             "Invalid PostgreSQL engine version")
    if target.database == "trove":
        _text(target.timescale_version)
        _require(re.fullmatch(r"[1-9][0-9]*\.[0-9]+\.[0-9]+", target.timescale_version) is not None,
                 "Invalid TimescaleDB engine version")
    else:
        _require(target.timescale_version is None, "Unexpected Keycloak TimescaleDB version")


def _database_inventory(target: DatabaseTarget, archive: Archive, objects: dict,
                        cut: datetime) -> tuple[_DatabaseInventory, frozenset[ObjectRef]]:
    """Project exactly the predecessor base, ancestry, and inclusive target WAL."""
    _validate_target(target)
    _require(target.database == archive.database and target.system_identifier == archive.system_identifier
             and target.archive_server == archive.server_name, "Database/archive lineage mismatch")

    base = next((item for item in archive.bases if item.base_id == target.base_id), None)
    _require(base is not None, "Missing predecessor base backup")
    _require(base.completed_at <= cut, "Base completed after checkpoint cut")
    histories = {item.timeline: item for item in archive.histories}
    ancestry = []
    timeline = target.timeline
    while timeline != 1:
        history = histories.get(timeline)
        _require(history is not None, "Missing target timeline history")
        ancestry.append(history)
        timeline = history.parent
    path = [1] + [history.timeline for history in reversed(ancestry)]
    _require(base.timeline in path, "Base is not on the target timeline ancestry")
    target_start = histories[target.timeline].fork_lsn if target.timeline != 1 else 0
    _require(target.target_lsn >= target_start, "Target precedes its timeline fork")

    required_wal = []
    start = base.start_lsn
    replay_path = path[path.index(base.timeline):]
    for index, timeline in enumerate(replay_path):
        last = index == len(replay_path) - 1
        boundary = target.target_lsn if last else histories[replay_path[index + 1]].fork_lsn
        if index == 0:
            _require(base.end_lsn <= boundary if last else base.end_lsn < boundary,
                     "Base ends after its recovery boundary")
        # The predecessor timeline ends immediately before the fork, the
        # successor starts at the fork. The target segment is always included.
        end = boundary if last else boundary - 1
        _require(start <= end, "Invalid WAL replay interval")
        first_segment = start // archive.wal_segment_size
        last_segment = end // archive.wal_segment_size
        segments = sorted((item for item in archive.wal if item.timeline == timeline
                           and first_segment <= item.number <= last_segment), key=lambda item: item.number)
        _require(len(segments) == last_segment - first_segment + 1, "Missing WAL segment")
        required_wal.extend(segments)
        start = boundary

    refs = tuple(base.files) + tuple(item.ref for item in ancestry + required_wal)
    # Bind immutable content and its position, but exclude mutable latest/active
    # flags and unrelated archive entries so new WAL does not invalidate a point.
    contents = tuple(_ArchiveContent(ref, objects[ref].content) for ref in refs)
    return _DatabaseInventory(archive.wal_segment_size, base, tuple(ancestry), tuple(required_wal), contents), frozenset(refs)


@dataclass(frozen=True)
class _ArchiveContent:
    ref: ObjectRef
    content: Content


@dataclass(frozen=True)
class _DatabaseInventory:
    wal_segment_size: int
    base: BaseBackup
    ancestry: tuple[TimelineHistory, ...]
    wal: tuple[WalSegment, ...]
    contents: tuple[_ArchiveContent, ...]


def database_inventory_digest(target: DatabaseTarget, archive: Archive,
                              versions: tuple[ObjectVersion, ...], cut: datetime, observed_at: datetime) -> str:
    """Compute a target inventory digest from normalized archive observations."""
    _time(cut)
    _time(observed_at)
    _require(cut <= observed_at, "Checkpoint cut follows observation")
    _record(archive, Archive)
    _scope(archive.scope, archive.scope)
    objects, _ = _validate_objects(versions, archive.scope, observed_at)
    _archive(archive, objects, archive.scope, observed_at)
    evidence, _ = _database_inventory(target, archive, objects, cut)
    return digest(evidence)


def _journal(inventory: JournalInventory, scope: Scope, epoch: int) -> dict:
    _record(inventory, JournalInventory)
    _scope(inventory.scope, scope)
    _digest(inventory.genesis_digest)
    _integer(inventory.reserved_through)
    _integer(inventory.realm_authority_revision)
    receipts = _unique(inventory.receipts, JournalReceipt, lambda item: item.sequence)
    _require(len(receipts) == inventory.reserved_through, "Incomplete or pending journal reservations")
    previous_epoch = 0
    for sequence, receipt in enumerate(sorted(receipts.values(), key=lambda item: item.sequence), start=1):
        _integer(receipt.sequence, 1)
        _integer(receipt.writer_epoch, 1, epoch)
        _require(receipt.sequence == sequence and receipt.writer_epoch >= previous_epoch, "Journal gap or epoch reversal")
        _digest(receipt.reservation_digest)
        _digest(receipt.result_digest)
        previous_epoch = receipt.writer_epoch
    for realm in _unique(inventory.checkpoint_realms, RealmObservation, lambda item: item.attempt).values():
        _text(realm.attempt)
        _integer(realm.writer_epoch, 1, epoch)
        _integer(realm.watermark, 0, inventory.reserved_through)
        _integer(realm.revision, 0, inventory.realm_authority_revision)
    return receipts


@dataclass(frozen=True)
class _JournalPrefix:
    genesis_digest: str
    receipts: tuple[JournalReceipt, ...]


def journal_receipt_digest(genesis_digest: str, receipts: tuple[JournalReceipt, ...]) -> str:
    return digest(_JournalPrefix(genesis_digest, receipts))


def _expiry(cut: datetime, policy: RetentionPolicy) -> datetime:
    try:
        return cut + timedelta(days=policy.window_days)
    except OverflowError:
        raise Refusal("Retention window exceeds supported time range") from None


@dataclass(frozen=True)
class _Point:
    published: PublishedCheckpoint
    objects: frozenset[ObjectRef]
    keys: frozenset[KeyRef]


def _manifest_dependencies(manifest: Manifest, inventory: Inventory, policy: RetentionPolicy,
                           objects: dict, keys: dict, archives: dict, receipts: dict,
                           paired_targets: dict[str, PairedTargetObservation]) -> tuple[frozenset[ObjectRef], frozenset[KeyRef]]:
    """Validate the recovery content independently of final manifest publication."""
    _record(manifest, Manifest)
    _scope(manifest.scope, inventory.scope)
    _integer(manifest.format_version, 1, 1)
    _integer(manifest.writer_epoch, 1, inventory.writer_epoch)
    _text(manifest.attempt)
    _time(manifest.cut)
    _time(manifest.expires_at)
    _require(manifest.cut <= inventory.observed_at and manifest.expires_at == _expiry(manifest.cut, policy),
             "Checkpoint time or configured expiry mismatch")
    _require(manifest.inventories_verified is True, "Checkpoint inventories are not verified")
    _require(type(manifest.revision) is str and re.fullmatch(r"[0-9a-f]{40}", manifest.revision) is not None
             and manifest.revision != "0" * 40, "Invalid reviewed revision")
    images = _unique(manifest.images, ImageDigest, lambda item: item.component)
    _require(set(images) == set(IMAGES), "Expected exactly four image components")
    for image in images.values():
        _text(image.component)
        _digest(image.digest)

    databases = _unique(manifest.databases, DatabaseCheckpoint, lambda item: item.target.database)
    _require(set(databases) == set(DATABASES), "Checkpoint must pair Trove and Keycloak")
    versions = set()
    for database in databases.values():
        target = database.target
        _record(target, DatabaseTarget)
        _text(target.archive_server)
        _digest(database.inventory_digest)
        archive = archives.get(target.archive_server)
        _require(archive is not None, "Missing database archive")
        evidence, refs = _database_inventory(target, archive, objects, manifest.cut)
        _require(database.inventory_digest == digest(evidence), "Database inventory digest mismatch")
        _require(not versions.intersection(refs), "Databases share a physical object reference")
        versions.update(refs)

    expected_pair = PairedTargetObservation(manifest.scope, manifest.attempt, manifest.writer_epoch,
                                            manifest.cut, databases["trove"].target, databases["keycloak"].target)
    _require(paired_targets.get(manifest.attempt) == expected_pair,
             "Independent paired database target observation mismatch")

    for artifact in _unique(manifest.artifacts, Artifact, lambda item: item.logical_key).values():
        _text(artifact.logical_key)
        _text(artifact.owner)
        _content(artifact.content)
        version = _object(objects, artifact.ref, "artifact", artifact.owner)
        _require(version.logical_key == artifact.logical_key and digest(version.content) == digest(artifact.content),
                 "Artifact inventory content, metadata or logical key mismatch")
        _require(artifact.ref not in versions, "Duplicate artifact object version")
        versions.add(artifact.ref)

    required_keys = set()
    for binding in _unique(manifest.required_keys, RequiredKey, lambda item: (item.purpose, item.key_id)).values():
        _key_identity(binding.purpose, binding.key_id)
        _key_ref(binding.ref)
        version = keys.get(binding.ref)
        _require(version is not None and version.pinned, "Missing required key version or retention pin")
        _require(KeyIdentity(binding.purpose, binding.key_id) in version.identities,
                 "Required logical key does not belong to its immutable version")
        required_keys.add(binding.ref)

    journal = manifest.journal
    _record(journal, JournalCheckpoint)
    _digest(journal.genesis_digest)
    _integer(journal.watermark, 0, inventory.journal.reserved_through)
    _integer(journal.reserved_through)
    _integer(journal.realm_authority_revision, 0, inventory.journal.realm_authority_revision)
    _digest(journal.receipt_digest)
    _require(journal.genesis_digest == inventory.journal.genesis_digest
             and journal.watermark == journal.reserved_through, "Wrong genesis or pending checkpoint journal")
    prefix = tuple(receipts[number] for number in range(1, journal.watermark + 1))
    _require(all(receipt.writer_epoch <= manifest.writer_epoch for receipt in prefix)
             and journal.receipt_digest == journal_receipt_digest(journal.genesis_digest, prefix),
             "Checkpoint journal receipt mismatch")

    realm = next((item for item in inventory.journal.checkpoint_realms if item.attempt == manifest.attempt), None)
    _require(realm == RealmObservation(manifest.attempt, manifest.writer_epoch, journal.watermark,
                                       journal.realm_authority_revision), "Independent realm observation mismatch")

    return frozenset(versions), frozenset(required_keys)


def _point(published: PublishedCheckpoint, inventory: Inventory, policy: RetentionPolicy,
           objects: dict, keys: dict, archives: dict, receipts: dict,
           paired_targets: dict[str, PairedTargetObservation]) -> _Point:
    manifest = published.manifest
    versions, required_keys = _manifest_dependencies(manifest, inventory, policy, objects, keys, archives, receipts, paired_targets)
    final = _object(objects, published.ref, "manifest", manifest.attempt)
    _require(final.latest and final.created_at >= manifest.cut and final.content.content_type == "application/json"
             and final.content.size == len(canonical_bytes(manifest)) and final.content.sha256 == digest(manifest),
             "Final manifest publication/readback mismatch")
    _require(all(objects[ref].created_at <= final.created_at for ref in versions)
             and all(keys[ref].created_at <= final.created_at for ref in required_keys),
             "Dependency created after final manifest publication")
    return _Point(published, versions | {published.ref}, required_keys)


def _validate_objects(versions: tuple[ObjectVersion, ...], scope: Scope, observed_at: datetime) -> tuple[dict, dict]:
    objects = _unique(versions, ObjectVersion, lambda item: item.ref)
    groups = {}
    for version in objects.values():
        _scope(version.scope, scope)
        _object_ref(version.ref)
        _text(version.owner)
        _time(version.created_at)
        _require(version.created_at <= observed_at, "Object observation predates version")
        _boolean(version.latest)
        _boolean(version.active)
        _require(type(version.kind) is str and version.kind in (*ARCHIVE_KINDS, "artifact", "manifest", "marker"),
                 "Unknown object ownership")
        if version.kind == "marker":
            _require(version.content is None, "Delete marker carries object content")
        else:
            _content(version.content)
        if version.kind == "artifact":
            _text(version.logical_key)
        else:
            _require(version.logical_key is None, "Unexpected artifact logical key")
        groups.setdefault((version.ref.bucket, version.ref.key), []).append(version)
    for group in groups.values():
        _require(sum(version.latest for version in group) == 1, "Incomplete or conflicting latest-version listing")
        latest = next(version for version in group if version.latest)
        _require(all(version.created_at <= latest.created_at for version in group),
                 "Object version ordering conflicts with latest version")
        owners = {(version.kind, version.owner, version.logical_key) for version in group if version.kind != "marker"}
        _require(len(owners) <= 1, "Conflicting object ownership across versions")
        if any(version.kind == "manifest" for version in group):
            _require(len(group) == 1, "Final manifest key is not immutable")

    return objects, groups


def validate_key_versions(versions: tuple[KeyVersion, ...], scope: Scope, observed_at: datetime) -> dict[KeyRef, KeyVersion]:
    """Check scoped version metadata shared by qualification and retention planning."""
    _scope(scope, scope)
    _time(observed_at)
    keys = _unique(versions, KeyVersion, lambda item: item.ref)
    for version in keys.values():
        _scope(version.scope, scope)
        _key_ref(version.ref)
        _time(version.created_at)
        _require(version.created_at <= observed_at, "Key observation predates version")
        for identity in _unique(version.identities, KeyIdentity, lambda item: (item.purpose, item.key_id)).values():
            _key_identity(identity.purpose, identity.key_id)
        for flag in (version.active, version.pinned, version.retirement_ready):
            _boolean(flag)
        _require(not (version.active and version.retirement_ready), "Active key marked ready for retirement")
    return keys


def _validate_inventory(inventory: Inventory, policy: RetentionPolicy) -> tuple:
    _record(inventory, Inventory)
    _record(policy, RetentionPolicy)
    _integer(policy.window_days, 1, 999999999)
    _scope(inventory.scope, inventory.scope)
    _integer(inventory.writer_epoch, 1)
    _time(inventory.observed_at)
    _require(inventory.complete is True and inventory.shared_roots_complete is True,
             "Partial inventory or unresolved shared roots")
    objects, groups = _validate_objects(inventory.objects, inventory.scope, inventory.observed_at)

    keys = validate_key_versions(inventory.keys, inventory.scope, inventory.observed_at)

    archives = _unique(inventory.archives, Archive, lambda item: item.server_name)
    systems = {}
    database_systems = {}
    archive_keys = {}
    for archive in archives.values():
        archive_keys[archive.server_name] = _archive(archive, objects, inventory.scope, inventory.observed_at)
        previous = systems.setdefault(archive.system_identifier, archive.database)
        _require(previous == archive.database, "Cluster system identifier shared by different databases")
        system = database_systems.setdefault(archive.database, archive.system_identifier)
        _require(system == archive.system_identifier, "Conflicting cluster system identifiers in dataset generation")
    for version in objects.values():
        if version.kind in ARCHIVE_KINDS:
            _require(version.owner in archives
                     and (version.ref.bucket, version.ref.key) in archive_keys[version.owner],
                     "Unclassified archive version")

    receipts = _journal(inventory.journal, inventory.scope, inventory.writer_epoch)
    paired_targets = _unique(inventory.paired_targets, PairedTargetObservation, lambda item: item.attempt)
    named_targets = set()
    for observation in paired_targets.values():
        _scope(observation.scope, inventory.scope)
        _text(observation.attempt)
        _integer(observation.writer_epoch, 1, inventory.writer_epoch)
        _time(observation.cut)
        _require(observation.cut <= inventory.observed_at, "Paired target observation follows inventory")
        _validate_target(observation.trove)
        _validate_target(observation.keycloak)
        _require(observation.trove.database == "trove" and observation.keycloak.database == "keycloak",
                 "Independent observation must pair Trove and Keycloak")
        for target in (observation.trove, observation.keycloak):
            name = (target.database, target.restore_name)
            _require(name not in named_targets, "Duplicate database restore point name")
            named_targets.add(name)
    points = {}
    final_refs = set()
    published_points = _unique(inventory.checkpoints, PublishedCheckpoint, lambda item: item.ref)
    for published in published_points.values():
        point = _point(published, inventory, policy, objects, keys, archives, receipts, paired_targets)
        manifest = published.manifest
        _require(manifest.attempt not in points, "Duplicate checkpoint attempt")
        points[manifest.attempt] = point
        final_refs.add(published.ref)
    _require(final_refs == {version.ref for version in objects.values() if version.kind == "manifest"},
             "Unaccounted final manifest version")

    for hold in _unique(inventory.holds, Hold, lambda item: item.hold_id).values():
        _text(hold.hold_id)
        _scope(hold.scope, inventory.scope)
        _require(type(hold.kind) is str and hold.kind in ("attempt", "restore", "active", "external"), "Unknown hold kind")
        _require(bool(hold.attempts or hold.objects or hold.keys), "Empty hold")
        _require(hold.kind != "restore" or bool(hold.attempts), "Restore hold must identify a complete checkpoint")
        for attempt in _unique(hold.attempts, str):
            _text(attempt)
            _require(attempt in points, "Held checkpoint is missing")
        for ref in _unique(hold.objects, ObjectRef):
            _object_ref(ref)
            _require(ref in objects, "Held object version is missing")
        for ref in _unique(hold.keys, KeyRef):
            _key_ref(ref)
            _require(ref in keys and keys[ref].pinned, "Held key version or pin is missing")
    return objects, keys, archives, points, groups


def validate_inventory(inventory: Inventory, policy: RetentionPolicy) -> tuple[str, ...]:
    """Validate all published points and return their attempt identities."""
    _, _, _, points, _ = _validate_inventory(inventory, policy)
    return tuple(sorted(points))


def plan_pruning(inventory: Inventory, policy: RetentionPolicy) -> PruningPlan:
    """Return a deterministic plan without altering the inventory or its contents."""
    objects, keys, archives, points, groups = _validate_inventory(inventory, policy)
    now = inventory.observed_at
    usable = {attempt for attempt, point in points.items() if now < point.published.manifest.expires_at}
    held = {attempt for hold in inventory.holds for attempt in hold.attempts}
    held_objects = {ref for hold in inventory.holds for ref in hold.objects}
    held_keys = {ref for hold in inventory.holds for ref in hold.keys}
    # A hold on the physical final manifest must also retain its dependencies.
    held.update(attempt for attempt, point in points.items() if point.published.ref in held_objects)
    _require(bool(usable or held), "No unexpired or explicitly held complete fallback; escalation required")

    retained = usable | held
    # A physically young or active manifest cannot be retired yet. Its entire
    # dependency set remains protected even after it leaves the usable window.
    retained.update(attempt for attempt, point in points.items()
                    if objects[point.published.ref].active
                    or now < _expiry(objects[point.published.ref].created_at, policy))
    reachable = {ref for attempt in retained for ref in points[attempt].objects} | held_objects
    # Keep pins referenced by any still-present manifest until a subsequent
    # inventory after manifest retirement and independent residual-copy accounting.
    referenced_keys = {ref for point in points.values() for ref in point.keys} | held_keys

    retired_manifests = []
    deletions = []
    kept = []
    for ref, version in sorted(objects.items()):
        if ref in reachable:
            reason = "Required by a retained checkpoint or hold"
        elif version.active or (version.kind in ARCHIVE_KINDS and archives[version.owner].active):
            reason = "Active version or archive continuity"
        elif version.kind == "marker":
            reason = "Delete marker retained to prevent exposure of older versions"
        elif now < _expiry(version.created_at, policy):
            reason = "Within configured version retention"
        elif version.latest and len(groups[(ref.bucket, ref.key)]) > 1:
            reason = "Removing latest version could expose an older version"
        else:
            decision = ObjectDecision(ref, "Expired and unreachable from all retained roots")
            if version.kind == "manifest":
                retired_manifests.append(decision)
            else:
                deletions.append(decision)
            continue
        kept.append(ObjectDecision(ref, reason))

    # Pin retirement follows observed object retirement and independent accounting.
    pin_candidates = []
    kept_keys = []
    for ref, version in sorted(keys.items()):
        if ref in referenced_keys:
            reason = "Referenced by a present checkpoint or hold"
        elif version.active:
            reason = "Active key version"
        elif not version.pinned:
            reason = "No managed retention pin to release"
        elif not version.retirement_ready:
            reason = "Residual-copy accounting has not established retirement safety"
        elif now < _expiry(version.created_at, policy):
            reason = "Within configured version retention"
        elif retired_manifests or deletions:
            reason = "Object retirement must be reconciled first"
        else:
            pin_candidates.append(KeyDecision(ref, "Expired unreferenced pin with verified residual-copy accounting"))
            continue
        kept_keys.append(KeyDecision(ref, reason))
    return PruningPlan(digest(inventory), digest(policy), now, tuple(sorted(usable)),
                       tuple(sorted(retained)), tuple(retired_manifests), tuple(deletions), tuple(kept),
                       tuple(pin_candidates), tuple(kept_keys))


def verify_plan(plan: PruningPlan, fresh: Inventory, policy: RetentionPolicy) -> None:
    """Refuse a changed plan, even if the new state would still allow some deletions."""
    _record(plan, PruningPlan)
    _time(plan.observed_at)
    _record(fresh, Inventory)
    _time(fresh.observed_at)
    _require(fresh.observed_at > plan.observed_at, "A new inventory observation is required")
    current = plan_pruning(fresh, policy)
    # Verify the original observation digest and exact eligibility at the
    # reviewed timestamp, before comparing eligibility at the fresh timestamp.
    # The digest includes the observation time even if no decision changes.
    try:
        original = plan_pruning(replace(fresh, observed_at=plan.observed_at), policy)
    except Refusal as error:
        raise Refusal(f"Stale or altered pruning plan; original observation no longer validates: {error}") from None
    _require(original == plan, "Stale or altered pruning plan; regenerate and review")
    _require(current == replace(original, observed_at=fresh.observed_at, inventory_digest=current.inventory_digest),
             "Stale or altered pruning plan; regenerate and review")
