# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Prepublication and exact conditional readback with injected authorities.

There is no live operator entry point. The independent evidence, complete
listings, verified owner approval and held exclusion must come from trusted
producers. Neither the manifest nor this module issues those authorities.
"""

from dataclasses import dataclass, replace
from datetime import datetime, timedelta
import base64
import hashlib
import re

import recovery_checkpoint as checkpoint
from recovery_inventory import BackupInventory, MultipartUpload, VersionObservation


MAX_MANIFEST_BYTES = 16 * 1024 * 1024
_require = checkpoint._require


@dataclass(frozen=True)
class CheckpointEvidence:
    """Independent exact observations for the coordinated database cut.

    The paired mark identifies the scope, attempt, epoch and cut of every
    member, including complete artifact and required-key closure. These are
    supplied by the recovery evidence producer, never projected from a draft.
    """

    paired: checkpoint.PairedTargetObservation
    databases: tuple[checkpoint.DatabaseCheckpoint, ...]
    journal: checkpoint.JournalCheckpoint
    realm: checkpoint.RealmObservation
    artifacts: tuple[checkpoint.Artifact, ...]
    required_keys: tuple[checkpoint.RequiredKey, ...]


@dataclass(frozen=True)
class Exclusion:
    scope: checkpoint.Scope
    identity: str


@dataclass(frozen=True)
class ExternalRoot:
    """Independently reviewed exclusive foreign-scope versions in this bucket."""

    scope: checkpoint.Scope
    refs: tuple[checkpoint.ObjectRef, ...]
    evidence_digest: str


@dataclass(frozen=True)
class BackupObservation:
    exclusion: Exclusion
    observed_at: datetime
    inventory: BackupInventory  # Complete, version-aware operator listing, including multipart uploads.
    external_roots: tuple[ExternalRoot, ...] = ()
    storage_time_lower_bound: datetime | None = None  # Fresh independently verified S3 time, whole seconds.


@dataclass(frozen=True)
class PublicationObservation:
    inventory: checkpoint.Inventory
    evidence: CheckpointEvidence
    backup: BackupObservation


@dataclass(frozen=True)
class PublicationPlan:
    action: str
    exclusion: Exclusion
    attempt: str
    writer_epoch: int
    environment: str
    account: str
    region: str
    bucket: str
    key: str
    observed_at: datetime
    earliest_publication_at: datetime
    inventory_digest: str
    backup_digest: str
    external_roots_digest: str
    evidence_digest: str
    manifest_digest: str
    policy_digest: str


@dataclass(frozen=True)
class PublicationApproval:
    """Exact operation retrieved from independently verified owner approval."""

    operation: PublicationPlan
    approved_operation_digest: str


@dataclass(frozen=True)
class PublicationResult:
    published: checkpoint.PublishedCheckpoint
    inventory: checkpoint.Inventory
    operation_digest: str


def manifest_key(scope: checkpoint.Scope, attempt: str) -> str:
    checkpoint._scope(scope, scope)
    _require(type(attempt) is str and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,127}", attempt) is not None,
             "Invalid checkpoint attempt key segment")
    return f"manifests/{scope.environment}/{scope.generation}/{attempt}.json"


def _backup(observation: BackupObservation, exclusion: Exclusion):
    checkpoint._record(observation, BackupObservation)
    checkpoint._record(observation.exclusion, Exclusion)
    checkpoint._scope(observation.exclusion.scope, exclusion.scope)
    checkpoint._text(observation.exclusion.identity)
    _require(observation.exclusion == exclusion, "Backup observation has another exclusion")
    checkpoint._time(observation.observed_at)
    if observation.storage_time_lower_bound is not None:
        checkpoint._time(observation.storage_time_lower_bound)
        _require(observation.storage_time_lower_bound.microsecond == 0
                 and observation.storage_time_lower_bound <= observation.observed_at,
                 "Invalid verified storage time bound")
    backup = observation.inventory
    checkpoint._record(backup, BackupInventory)
    _require(type(backup.environment) is str and re.fullmatch(r"[a-z][a-z0-9]{1,15}", backup.environment) is not None
             and type(backup.account) is str and re.fullmatch(r"[0-9]{12}", backup.account) is not None
             and type(backup.region) is str and re.fullmatch(r"[a-z]{2}(?:-[a-z]+)+-[0-9]+", backup.region) is not None
             and type(backup.bucket) is str and len(backup.bucket) <= 63
             and re.fullmatch(rf"trove-{backup.environment}-backups-[a-z0-9]+", backup.bucket) is not None
             and not backup.bucket.endswith(("-s3alias", "-an")), "Unknown protected backup bucket identity")
    rows = checkpoint._unique(backup.versions, VersionObservation, lambda row: row.ref)
    groups = {}
    for row in rows.values():
        checkpoint._object_ref(row.ref)
        _require(row.ref.bucket == backup.bucket, "Foreign physical version in backup listing")
        checkpoint._boolean(row.latest)
        checkpoint._boolean(row.delete_marker)
        checkpoint._time(row.last_modified)
        _require(row.last_modified <= observation.observed_at, "Backup observation predates version")
        if row.delete_marker:
            _require(row.size is None, "Delete marker carries content")
        else:
            checkpoint._integer(row.size)
        groups.setdefault(row.ref.key, []).append(row)
    _require(len({ref.version_id for ref in rows}) == len(rows), "Conflicting physical version identifiers")
    for versions in groups.values():
        latest = [row for row in versions if row.latest]
        _require(len(latest) == 1 and all(row.last_modified <= latest[0].last_modified for row in versions),
                 "Unknown physical version ordering")
    for upload in checkpoint._unique(backup.uploads, MultipartUpload, lambda row: row.upload_id).values():
        checkpoint._text(upload.key)
        checkpoint._text(upload.upload_id)
        checkpoint._time(upload.initiated)
        _require(upload.initiated <= observation.observed_at, "Backup observation predates upload")
    return backup, rows, groups


def _reconcile_physical(observation, inventory, objects, archives, backup, physical):
    # All versions of shared artifact keys and scoped archive/manifest keys
    # belong in the checkpoint inventory, including markers and external holds.
    protected = ("databases/", "artifacts/", "manifests/")
    manifest_prefix = f"manifests/{inventory.scope.environment}/{inventory.scope.generation}/"
    _require(all(re.fullmatch(r"[a-z0-9][a-z0-9-]{0,62}", name) for name in archives), "Invalid archive server prefix")
    scoped_prefixes = ("artifacts/", manifest_prefix, *(f"databases/{name}/" for name in archives))
    _require(all(ref.bucket == backup.bucket for ref in objects), "Scoped physical inventory spans unobserved backup buckets")

    def under(key, prefixes):
        return any(key == prefix[:-1] or key.startswith(prefix) for prefix in prefixes)

    def scoped(key):
        return under(key, scoped_prefixes)

    for ref, obj in objects.items():
        row = physical.get(ref)
        _require(row is not None and row.last_modified == obj.created_at and row.latest is obj.latest
                 and row.delete_marker == (obj.kind == "marker") and row.size == (obj.content.size if obj.content else None),
                 "Independent physical inventory differs from checkpoint inventory")
        if obj.kind in checkpoint.ARCHIVE_KINDS:
            _require(ref.key.startswith(f"databases/{obj.owner}/"), "Archive version outside its archive prefix")
        elif obj.kind == "artifact":
            _require(ref.key.startswith("artifacts/"), "Artifact version outside the backup artifact prefix")
        elif obj.kind == "manifest":
            _require(ref.key == manifest_key(inventory.scope, obj.owner), "Manifest version outside its exact scoped attempt key")
        elif obj.kind == "marker":
            _require(ref.key.startswith(scoped_prefixes), "Delete marker outside known scoped backup prefixes")

    foreign = {}
    root_keys = {}
    for root in checkpoint._unique(observation.external_roots, ExternalRoot, lambda item: item.scope).values():
        checkpoint._scope(root.scope, root.scope)
        checkpoint._digest(root.evidence_digest)
        _require(root.scope != inventory.scope and bool(root.refs), "Invalid exclusive external root")
        for ref in checkpoint._unique(root.refs, checkpoint.ObjectRef):
            checkpoint._object_ref(ref)
            foreign_manifest = f"manifests/{root.scope.environment}/{root.scope.generation}/"
            archive_root = re.match(r"^databases/[a-z0-9][a-z0-9-]{0,62}/", ref.key)
            _require(ref in physical and not scoped(ref.key) and ref not in foreign
                     and (archive_root is not None or ref.key.startswith(foreign_manifest)),
                     "Unverified or overlapping external root version")
            prefix = archive_root.group() if archive_root else foreign_manifest
            _require(root_keys.setdefault(prefix, root.scope) == root.scope, "Conflicting external root ownership")
            foreign[ref] = root.scope
    _require(all(ref in objects or ref in foreign for ref in physical
                 if scoped(ref.key) or under(ref.key, protected)), "Unaccounted protected backup version or marker")
    _require(not any(scoped(upload.key) or under(upload.key, protected) for upload in backup.uploads),
             "Pending multipart upload in protected backup inventory")


def _earliest_publication(manifest, objects, keys, versions, required_keys):
    latest = max(manifest.cut, *(objects[ref].created_at for ref in versions),
                 *(keys[ref].created_at for ref in required_keys))
    # S3 LastModified has whole-second precision. A floor could precede a
    # full-precision cut or key creation even though the write occurs later.
    second = latest.replace(microsecond=0)
    return second + timedelta(seconds=1) if latest.microsecond else second


def _validate_evidence(manifest, inventory, evidence):
    checkpoint._record(evidence, CheckpointEvidence)
    checkpoint._record(evidence.paired, checkpoint.PairedTargetObservation)
    checkpoint._record(evidence.journal, checkpoint.JournalCheckpoint)
    checkpoint._record(evidence.realm, checkpoint.RealmObservation)
    checkpoint._scope(evidence.paired.scope, inventory.scope)
    for target in (evidence.paired.trove, evidence.paired.keycloak):
        checkpoint._record(target, checkpoint.DatabaseTarget)
    for members, kind in ((evidence.databases, checkpoint.DatabaseCheckpoint), (evidence.artifacts, checkpoint.Artifact),
                          (evidence.required_keys, checkpoint.RequiredKey)):
        checkpoint._unique(members, kind)
    for database in evidence.databases:
        checkpoint._record(database.target, checkpoint.DatabaseTarget)
    for artifact in evidence.artifacts:
        checkpoint._object_ref(artifact.ref)
        checkpoint._content(artifact.content)
    for key in evidence.required_keys:
        checkpoint._key_ref(key.ref)
        checkpoint._key_identity(key.purpose, key.key_id)
    paired = next((item for item in inventory.paired_targets if item.attempt == manifest.attempt), None)
    realm = next((item for item in inventory.journal.checkpoint_realms if item.attempt == manifest.attempt), None)
    _require(paired is not None and checkpoint.digest(evidence.paired) == checkpoint.digest(paired)
             and realm is not None and checkpoint.digest(evidence.realm) == checkpoint.digest(realm)
             and checkpoint.digest(evidence.databases) == checkpoint.digest(manifest.databases)
             and checkpoint.digest(evidence.journal) == checkpoint.digest(manifest.journal)
             and checkpoint.digest(evidence.artifacts) == checkpoint.digest(manifest.artifacts)
             and checkpoint.digest(evidence.required_keys) == checkpoint.digest(manifest.required_keys),
             "Independent checkpoint, artifact or key closure differs from proposed manifest")


def prepare_publication(manifest: checkpoint.Manifest, observation: PublicationObservation,
                        policy: checkpoint.RetentionPolicy) -> PublicationPlan:
    """Validate all existing points and a proposed point without a final object reference."""
    checkpoint._record(observation, PublicationObservation)
    checkpoint._record(manifest, checkpoint.Manifest)
    inventory = observation.inventory
    objects, keys, archives, points, _ = checkpoint._validate_inventory(inventory, policy)
    checkpoint._record(observation.backup, BackupObservation)
    checkpoint._record(observation.backup.exclusion, Exclusion)
    exclusion = observation.backup.exclusion
    checkpoint._scope(exclusion.scope, inventory.scope)
    _require(observation.backup.observed_at == inventory.observed_at, "Backup and checkpoint observations differ in time")
    backup, physical, groups = _backup(observation.backup, exclusion)
    key = manifest_key(inventory.scope, manifest.attempt)
    _require(manifest.attempt not in points and key not in groups
             and not any(upload.key == key for upload in backup.uploads), "Checkpoint attempt or manifest key already exists")
    receipts = {item.sequence: item for item in inventory.journal.receipts}
    paired = {item.attempt: item for item in inventory.paired_targets}
    versions, required_keys = checkpoint._manifest_dependencies(manifest, inventory, policy, objects, keys, archives, receipts, paired)
    _validate_evidence(manifest, inventory, observation.evidence)
    _require(manifest.writer_epoch == inventory.writer_epoch and manifest.journal.watermark == inventory.journal.reserved_through
             and manifest.journal.realm_authority_revision == inventory.journal.realm_authority_revision
             and inventory.observed_at < manifest.expires_at, "New checkpoint is stale or expired")
    _reconcile_physical(observation.backup, inventory, objects, archives, backup, physical)
    earliest = _earliest_publication(manifest, objects, keys, versions, required_keys)
    _require(earliest < manifest.expires_at, "No safe publication second before checkpoint expiry")
    raw = checkpoint.canonical_bytes(manifest)
    _require(len(raw) <= MAX_MANIFEST_BYTES, "Manifest exceeds publication size limit")
    return PublicationPlan("create-checkpoint", exclusion, manifest.attempt, manifest.writer_epoch, backup.environment,
                           backup.account, backup.region, backup.bucket, key, inventory.observed_at, earliest,
                           checkpoint.digest(inventory), checkpoint.digest(backup), checkpoint.digest(observation.backup.external_roots),
                           checkpoint.digest(observation.evidence),
                           checkpoint.digest(manifest), checkpoint.digest(policy))


def _current_version(plan, manifest, policy, observation, before_inventory, after, prewrite_time):
    checkpoint._record(observation, PublicationObservation)
    checkpoint._record(observation.inventory, checkpoint.Inventory)
    checkpoint._record(observation.backup, BackupObservation)
    _require(observation.backup.observed_at == observation.inventory.observed_at,
             "Backup and checkpoint observations differ in time")
    backup, _, groups = _backup(observation.backup, plan.exclusion)
    rows = groups.get(plan.key, [])
    _require(after < observation.inventory.observed_at < manifest.expires_at and len(rows) == 1
             and rows[0].latest is True and not rows[0].delete_marker
             and not any(upload.key == plan.key for upload in backup.uploads), "Unknown or conflicting final manifest version")
    row = rows[0]
    _require(row.last_modified >= prewrite_time and row.last_modified.microsecond == 0,
             "Final manifest version predates the fresh publication inventory")
    original = replace(backup, versions=tuple(item for item in backup.versions if item.ref != row.ref))
    _require(checkpoint.digest(original) == plan.backup_digest
             and checkpoint.digest(observation.backup.external_roots) == plan.external_roots_digest,
             "Physical backup inventory or external roots changed during publication")
    published = checkpoint.PublishedCheckpoint(manifest, row.ref)
    version = checkpoint.ObjectVersion(plan.exclusion.scope, row.ref, "manifest", plan.attempt, None,
                                       checkpoint.Content(len(checkpoint.canonical_bytes(manifest)), plan.manifest_digest,
                                                          "application/json", ()), row.last_modified, True, False)
    expected = replace(before_inventory, observed_at=observation.inventory.observed_at,
                       objects=before_inventory.objects + (version,), checkpoints=before_inventory.checkpoints + (published,))
    _require(checkpoint.digest(observation.inventory) == checkpoint.digest(expected)
             and checkpoint.digest(observation.evidence) == plan.evidence_digest,
             "Independent checkpoint inventory or closure changed during publication")
    _validate_evidence(manifest, observation.inventory, observation.evidence)
    checkpoint.validate_inventory(observation.inventory, policy)
    return row, backup, published


def _read_manifest(client, plan, row, raw):
    body = None
    try:
        result = client.get_object(Bucket=plan.bucket, Key=plan.key, VersionId=row.ref.version_id, ExpectedBucketOwner=plan.account)
        body = result["Body"]
        _require(result["VersionId"] == row.ref.version_id and result["LastModified"] == row.last_modified
                 and result.get("DeleteMarker", False) is False and type(result["ContentLength"]) is int
                 and result["ContentLength"] == row.size == len(raw) and result["ContentType"] == "application/json"
                 and result.get("ServerSideEncryption") == "AES256" and result.get("Metadata", {}) == {}
                 and type(result.get("MissingMeta", 0)) is int and result.get("MissingMeta", 0) == 0,
                 "Final manifest version metadata differs")
        _require(result.get("ETag") == '"' + hashlib.md5(raw, usedforsecurity=False).hexdigest() + '"'
                 and "PartsCount" not in result and result.get("ChecksumType", "FULL_OBJECT") == "FULL_OBJECT",
                 "Final manifest lacks single PUT metadata")
        offset = 0
        while offset < len(raw):
            limit = min(65536, len(raw) - offset)
            part = body.read(limit)
            _require(type(part) is bytes and 0 < len(part) <= limit and part == raw[offset:offset + len(part)],
                     "Final manifest bytes differ")
            offset += len(part)
        _require(body.read(1) == b"", "Final manifest has trailing bytes")
    finally:
        if body is not None:
            body.close()


def publish_checkpoint(plan: PublicationPlan, manifest: checkpoint.Manifest, policy: checkpoint.RetentionPolicy, *,
                       observe, consume_approval, verify_exclusion, client) -> PublicationResult:
    """One conditional create under caller-held exclusion, followed by independent readback.

    The approval callback must atomically consume an independently issued
    owner-approved operation, and the exclusion callback must observe the still-held fence.
    The observer must independently inventory the actual final object after
    creation, including its published manifest record. No default implementation
    or live storage session is available here.
    """
    try:
        checkpoint._record(plan, PublicationPlan)
        _require(plan.action == "create-checkpoint" and checkpoint.digest(manifest) == plan.manifest_digest
                 and checkpoint.digest(policy) == plan.policy_digest, "Reviewed publication content differs")
        operation_digest = checkpoint.digest(plan)

        def fenced():
            held = verify_exclusion()
            checkpoint._record(held, Exclusion)
            _require(held == plan.exclusion, "Reviewed publication exclusion is not held")

        fenced()
        approval = consume_approval(operation_digest)
        checkpoint._record(approval, PublicationApproval)
        checkpoint._record(approval.operation, PublicationPlan)
        _require(checkpoint.digest(approval.operation) == operation_digest and approval.approved_operation_digest == operation_digest,
                 "Exact reviewed checkpoint publication has no owner approval")
        fenced()
        fresh = observe()
        reviewed = prepare_publication(manifest, fresh, policy)
        _require(reviewed.observed_at > plan.observed_at, "A new publication observation is required")
        original = replace(reviewed, observed_at=plan.observed_at,
                           inventory_digest=checkpoint.digest(replace(fresh.inventory, observed_at=plan.observed_at)))
        _require(checkpoint.digest(original) == operation_digest, "Stale or altered checkpoint publication plan")
        prewrite_time = fresh.backup.storage_time_lower_bound
        _require(prewrite_time is not None and reviewed.earliest_publication_at <= prewrite_time
                 and prewrite_time == reviewed.observed_at.replace(microsecond=0)
                 and prewrite_time < manifest.expires_at, "Verified storage time cannot establish safe publication order")
        fenced()
        raw = checkpoint.canonical_bytes(manifest)
        checksum = base64.b64encode(hashlib.sha256(raw).digest()).decode("ascii")
        # No automatic second PUT. A transport or server failure may have
        # left the approved final version present. A definitive client-side
        # service refusal is not authority to adopt another writer's object.
        try:
            receipt = client.put_object(Bucket=plan.bucket, Key=plan.key, ExpectedBucketOwner=plan.account,
                                        IfNoneMatch="*", Body=raw, ContentLength=len(raw), ContentType="application/json",
                                        ServerSideEncryption="AES256", ChecksumSHA256=checksum)
        except Exception as error:
            response = getattr(error, "response", None)
            if type(response) is dict:
                metadata = response.get("ResponseMetadata", {})
                code = response.get("Error", {})
                status = metadata.get("HTTPStatusCode") if type(metadata) is dict else None
                _require(not (type(status) is int and 400 <= status < 500) and
                         not (type(code) is dict and code.get("Code") in ("PreconditionFailed", "ConditionalRequestConflict")),
                         "Conditional manifest creation was refused by storage")
            receipt = None
        fenced()
        first = observe()
        row, backup, _ = _current_version(plan, manifest, policy, first, fresh.inventory, reviewed.observed_at, prewrite_time)
        if type(receipt) is dict:
            if "VersionId" in receipt:
                _require(receipt["VersionId"] == row.ref.version_id, "PUT and observed immutable version differ")
            if "ChecksumSHA256" in receipt:
                _require(receipt["ChecksumSHA256"] == checksum, "PUT and manifest checksum differ")
        _read_manifest(client, plan, row, raw)
        fenced()
        final = observe()
        latest, final_backup, published = _current_version(plan, manifest, policy, final, fresh.inventory, first.inventory.observed_at, prewrite_time)
        _require(latest == row and checkpoint.digest(final_backup) == checkpoint.digest(backup),
                 "Final manifest version changed during readback")
        fenced()
        return PublicationResult(published, final.inventory, operation_digest)
    except Exception:
        # The SDK or evidence producer may include private data in diagnostics.
        raise checkpoint.Refusal("Could not establish an approved immutable checkpoint publication") from None
