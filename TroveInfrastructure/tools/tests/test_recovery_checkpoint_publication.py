# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import base64
from dataclasses import replace
from datetime import timedelta
import hashlib
from io import BytesIO
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import recovery_checkpoint as checkpoint  # noqa: E402
import recovery_checkpoint_publication as publication  # noqa: E402
from recovery_inventory import BackupInventory, MultipartUpload, VersionObservation  # noqa: E402
import test_recovery_checkpoint as fixtures  # noqa: E402


BUCKET = "trove-dev-backups-fixture"
ACCOUNT = "123456789012"
SCOPE, POLICY = fixtures.SCOPE, fixtures.POLICY
NOW = fixtures.day(14)


def published_fixture():
    original_version = fixtures.version

    def version(*args, **kwargs):
        obj = original_version(*args, **kwargs)
        # Version IDs are opaque, unique values in the synthetic physical listing.
        key = obj.ref.key
        if obj.kind in checkpoint.ARCHIVE_KINDS:
            key = "databases/" + key
        elif obj.kind == "artifact":
            key = "artifacts/" + key
        elif obj.kind == "manifest":
            key = publication.manifest_key(SCOPE, obj.owner)
        ref = replace(obj.ref, bucket=BUCKET, key=key, version_id="fixture-" + hashlib.sha256(key.encode()).hexdigest())
        return replace(obj, ref=ref)

    with patch.object(fixtures, "version", side_effect=version):
        return fixtures.Fixture()


def physical_rows(objects):
    return tuple(VersionObservation(item.ref, item.created_at, item.latest, item.kind == "marker",
                                    item.content.size if item.content else None) for item in objects)


class SyntheticStorage:
    """A versioned S3-shaped stand-in. No network, credentials or SDK import."""

    def __init__(self, manifest, key):
        self.manifest = manifest
        self.key = key
        self.calls = []
        self.rows = []
        self.raw = None
        self.response = {}
        self.get_override = {}
        self.streams = []
        self.ambiguous = False
        self.no_create = False
        self.service_refusal = False
        self.created_at = NOW + timedelta(seconds=2)

    def put_object(self, **request):
        self.calls.append(("put", request))
        if request.get("IfNoneMatch") != "*" or self.rows:
            raise AssertionError("Synthetic storage refused nonconditional or repeated creation")
        if not self.no_create:
            self.raw = request["Body"]
            self.rows = [VersionObservation(checkpoint.ObjectRef(BUCKET, self.key, "new-immutable-version"),
                                            self.created_at, True, False, len(self.raw))]
        if self.service_refusal:
            error = RuntimeError("synthetic definitive refusal")
            error.response = {"ResponseMetadata": {"HTTPStatusCode": 412}, "Error": {"Code": "PreconditionFailed"}}
            raise error
        if self.ambiguous or self.no_create:
            raise RuntimeError("synthetic private transport diagnostic")
        return {"VersionId": self.rows[0].ref.version_id,
                "ChecksumSHA256": request["ChecksumSHA256"]} | self.response

    def get_object(self, **request):
        self.calls.append(("get", request))
        row = self.rows[0]
        body = self.get_override.get("Body")
        if body is None:
            body = BytesIO(self.raw)
        self.streams.append(body)
        return {"Body": body, "VersionId": row.ref.version_id, "LastModified": row.last_modified,
                "ContentLength": len(self.raw), "ContentType": "application/json", "ServerSideEncryption": "AES256",
                "Metadata": {}, "ETag": '"' + hashlib.md5(self.raw, usedforsecurity=False).hexdigest() + '"'} | self.get_override


class PublicationTests(unittest.TestCase):
    def setUp(self):
        fixture = published_fixture()
        self.manifest = fixture.points[1].manifest
        self.key = publication.manifest_key(SCOPE, self.manifest.attempt)
        self.inventory = replace(fixture.inventory, objects=tuple(obj for obj in fixture.inventory.objects
                                                                  if obj.ref != fixture.points[1].ref),
                                 checkpoints=(fixture.points[0],))
        self.evidence = publication.CheckpointEvidence(fixture.paired_targets[1], self.manifest.databases,
                                                       self.manifest.journal, fixture.realm_observations[1],
                                                       self.manifest.artifacts, self.manifest.required_keys)
        self.exclusion = publication.Exclusion(SCOPE, "synthetic-exclusion")
        self.physical = BackupInventory("dev", ACCOUNT, "us-west-2", BUCKET, physical_rows(self.inventory.objects), ())
        self.storage = SyntheticStorage(self.manifest, self.key)
        self.observations = 0
        self.pre_change = lambda observation: observation
        self.post_change = lambda observation: observation
        self.held = self.exclusion
        self.external_roots = ()
        self.operation = self.prepare()
        self.approval = publication.PublicationApproval(self.operation, checkpoint.digest(self.operation))
        self.approval_consumed = False

    def observation(self, at=NOW, *, inventory=None, evidence=None, physical=None, exclusion=None):
        return publication.PublicationObservation(replace(inventory or self.inventory, observed_at=at),
                                                   evidence or self.evidence,
                                                   publication.BackupObservation(exclusion or self.exclusion, at,
                                                                                 physical or self.physical,
                                                                                 self.external_roots, at.replace(microsecond=0)))

    def prepare(self, manifest=None, observation=None):
        return publication.prepare_publication(manifest or self.manifest, observation or self.observation(), POLICY)

    def observe(self):
        self.observations += 1
        if self.observations == 1:
            return self.pre_change(self.observation(NOW + timedelta(seconds=1)))
        if not self.storage.rows:
            return self.observation(NOW + timedelta(seconds=self.observations + 1))
        row = self.storage.rows[0]
        raw = self.storage.raw
        content = checkpoint.Content(len(raw), "sha256:" + hashlib.sha256(raw).hexdigest(), "application/json", ())
        obj = checkpoint.ObjectVersion(SCOPE, row.ref, "manifest", self.manifest.attempt, None, content,
                                       row.last_modified, True, False)
        inventory = replace(self.inventory, objects=self.inventory.objects + (obj,),
                            checkpoints=self.inventory.checkpoints + (checkpoint.PublishedCheckpoint(self.manifest, row.ref),))
        physical = replace(self.physical, versions=self.physical.versions + tuple(self.storage.rows))
        return self.post_change(self.observation(NOW + timedelta(seconds=self.observations + 1),
                                                 inventory=inventory, physical=physical))

    def refresh_approval(self, at=NOW):
        self.operation = self.prepare(observation=self.observation(at))
        self.approval = publication.PublicationApproval(self.operation, checkpoint.digest(self.operation))
        self.approval_consumed = False

    def approve(self, digest):
        self.assertEqual(digest, checkpoint.digest(self.operation))
        if self.approval_consumed:
            return None
        self.approval_consumed = True
        return self.approval

    def publish(self, **changes):
        parameters = dict(plan=self.operation, manifest=self.manifest, policy=POLICY, observe=self.observe,
                          consume_approval=self.approve, verify_exclusion=lambda: self.held, client=self.storage)
        return publication.publish_checkpoint(**(parameters | changes))

    def refuse_before_write(self, **changes):
        with self.assertRaises(checkpoint.Refusal):
            self.publish(**changes)
        self.assertEqual(self.storage.calls, [])

    def test_prepares_without_final_reference_and_creates_exact_immutable_version(self):
        self.assertEqual(checkpoint.validate_inventory(self.inventory, POLICY), ("old",))
        self.assertEqual(self.operation.key, self.key)
        self.assertEqual(self.operation.inventory_digest, checkpoint.digest(self.inventory))
        result = self.publish()
        self.assertEqual(result.published.ref, self.storage.rows[0].ref)
        self.assertEqual(checkpoint.validate_inventory(result.inventory, POLICY), ("new", "old"))
        self.assertEqual(result.operation_digest, checkpoint.digest(self.operation))
        self.assertEqual([action for action, _ in self.storage.calls], ["put", "get"])
        request = self.storage.calls[0][1]
        raw = checkpoint.canonical_bytes(self.manifest)
        self.assertEqual(request, {"Bucket": BUCKET, "Key": self.key, "ExpectedBucketOwner": ACCOUNT,
                                  "IfNoneMatch": "*", "Body": raw, "ContentLength": len(raw),
                                  "ContentType": "application/json", "ServerSideEncryption": "AES256",
                                  "ChecksumSHA256": base64.b64encode(hashlib.sha256(raw).digest()).decode()})
        self.assertEqual(self.storage.calls[1][1], {"Bucket": BUCKET, "Key": self.key, "ExpectedBucketOwner": ACCOUNT,
                                                   "VersionId": result.published.ref.version_id})
        self.assertTrue(all(stream.closed for stream in self.storage.streams))

    def test_first_checkpoint_can_be_published_without_any_prior_manifest(self):
        self.inventory = replace(self.inventory, checkpoints=(),
                                 objects=tuple(item for item in self.inventory.objects if item.kind != "manifest"))
        self.physical = replace(self.physical, versions=physical_rows(self.inventory.objects))
        self.operation = self.prepare()
        self.approval = publication.PublicationApproval(self.operation, checkpoint.digest(self.operation))
        result = self.publish()
        self.assertEqual(checkpoint.validate_inventory(result.inventory, POLICY), ("new",))

    def test_no_final_object_fabrication_and_all_prior_points_validated(self):
        with self.assertRaises(checkpoint.Refusal):
            self.prepare(observation=self.observation(at=self.manifest.expires_at))
        old = next(obj for obj in self.inventory.objects if obj.kind == "manifest")
        corrupt = replace(old, content=replace(old.content, sha256=checkpoint.digest("different")))
        broken = replace(self.inventory, objects=tuple(corrupt if item.ref == old.ref else item for item in self.inventory.objects))
        for inventory in (broken, replace(self.inventory, complete=False), replace(self.inventory, shared_roots_complete=False)):
            with self.assertRaises(checkpoint.Refusal):
                self.prepare(observation=self.observation(inventory=inventory))
        with self.assertRaises(checkpoint.Refusal):
            self.prepare(observation=self.observation(evidence=replace(self.evidence, artifacts=())))
        # An invented immutable ref cannot pass even if the draft and closure agree.
        artifact = self.manifest.artifacts[0]
        made_up = replace(artifact, ref=replace(artifact.ref, version_id="invented"))
        candidate = replace(self.manifest, artifacts=(made_up, *self.manifest.artifacts[1:]))
        with self.assertRaises(checkpoint.Refusal):
            self.prepare(candidate, self.observation(evidence=replace(self.evidence, artifacts=candidate.artifacts)))

    def test_exact_independent_pair_database_journal_realm_and_closures_required(self):
        for evidence in (replace(self.evidence, paired=replace(self.evidence.paired, attempt="other")),
                         replace(self.evidence, databases=self.evidence.databases[:1]),
                         replace(self.evidence, journal=replace(self.evidence.journal, receipt_digest=fixtures.GENESIS)),
                         replace(self.evidence, realm=replace(self.evidence.realm, revision=0)),
                         replace(self.evidence, artifacts=self.evidence.artifacts[:1]),
                         replace(self.evidence, required_keys=())):
            with self.subTest(evidence=type(evidence).__name__), self.assertRaises(checkpoint.Refusal):
                self.prepare(observation=self.observation(evidence=evidence))
        for manifest in (replace(self.manifest, artifacts=()), replace(self.manifest, required_keys=()),
                         replace(self.manifest, inventories_verified=False), replace(self.manifest, attempt="../new")):
            with self.assertRaises(checkpoint.Refusal):
                self.prepare(manifest)

    def test_existing_marker_pending_target_and_partial_physical_listing_refused(self):
        ref = checkpoint.ObjectRef(BUCKET, self.key, "existing-version")
        for row in (VersionObservation(ref, NOW, True, False, 4), VersionObservation(ref, NOW, True, True, None),
                    VersionObservation(replace(ref, version_id="null"), NOW, True, False, 4)):
            with self.assertRaises(checkpoint.Refusal):
                self.prepare(observation=self.observation(physical=replace(self.physical, versions=self.physical.versions + (row,))))
        upload = MultipartUpload(self.key, "pending", NOW)
        with self.assertRaises(checkpoint.Refusal):
            self.prepare(observation=self.observation(physical=replace(self.physical, uploads=(upload,))))
        with self.assertRaises(checkpoint.Refusal):
            self.prepare(observation=self.observation(physical=replace(self.physical, versions=self.physical.versions[1:])))

    def test_omitted_versions_markers_and_uploads_across_protected_prefixes(self):
        known = [obj.ref.key for obj in self.inventory.objects if obj.kind in ("base", "artifact", "manifest")]
        unknown = ["databases/trove-archive/unlisted", "databases/keycloak-archive/unlisted",
                   "artifacts/unlisted", publication.manifest_key(SCOPE, "unlisted"),
                   "databases/unclassified-archive/unlisted"]
        for key in known + unknown:
            existing = next((row for row in self.physical.versions if row.ref.key == key), None)
            for marker in (False, True):
                with self.subTest(key=key, marker=marker), self.assertRaises(checkpoint.Refusal):
                    # An omitted noncurrent row leaves every listed current
                    # reference's metadata unchanged, exercising reverse reconciliation.
                    extra = VersionObservation(checkpoint.ObjectRef(BUCKET, key, "omitted"),
                                               existing.last_modified if existing else NOW, existing is None,
                                               marker, None if marker else 7)
                    self.prepare(observation=self.observation(physical=replace(self.physical,
                        versions=self.physical.versions + (extra,))))
            with self.subTest(upload=key), self.assertRaises(checkpoint.Refusal):
                self.prepare(observation=self.observation(physical=replace(self.physical,
                    uploads=(MultipartUpload(key, "pending", NOW),))))

    def test_classified_noncurrent_artifact_and_marker_reconcile_both_ways(self):
        orphan = next(obj for obj in self.inventory.objects if obj.ref.key == "artifacts/orphan")
        old = replace(orphan, latest=False)
        marker = checkpoint.ObjectVersion(SCOPE, replace(orphan.ref, version_id="marker"), "marker", orphan.owner,
                                          None, None, NOW, True, False)
        inventory = replace(self.inventory, objects=tuple(old if item.ref == orphan.ref else item for item in self.inventory.objects) + (marker,))
        physical = replace(self.physical, versions=physical_rows(inventory.objects))
        self.prepare(observation=self.observation(inventory=inventory, physical=physical))
        with self.assertRaises(checkpoint.Refusal):
            self.prepare(observation=self.observation(inventory=inventory, physical=replace(physical,
                versions=tuple(row for row in physical.versions if row.ref != old.ref))))

    def test_prior_manifest_must_have_exact_scoped_attempt_key(self):
        old = self.inventory.checkpoints[0]
        foreign_environment = replace(SCOPE, environment="44444444-4444-4444-8444-444444444444")
        for key in (publication.manifest_key(fixtures.OTHER_SCOPE, old.manifest.attempt),
                    publication.manifest_key(foreign_environment, old.manifest.attempt),
                    publication.manifest_key(SCOPE, "different-attempt"), "manifests/old"):
            with self.subTest(key=key):
                ref = replace(old.ref, key=key)
                inventory = replace(self.inventory, checkpoints=(replace(old, ref=ref),),
                                    objects=tuple(replace(item, ref=ref) if item.ref == old.ref else item
                                                  for item in self.inventory.objects))
                physical = replace(self.physical, versions=physical_rows(inventory.objects))
                self.assertEqual(checkpoint.validate_inventory(inventory, POLICY), ("old",))
                with self.assertRaises(checkpoint.Refusal):
                    self.prepare(observation=self.observation(inventory=inventory, physical=physical))

    def test_standalone_foreign_marker_requires_exact_external_root(self):
        for key in ("databases/retained-other/wal/deleted", publication.manifest_key(fixtures.OTHER_SCOPE, "retired")):
            with self.subTest(key=key):
                ref = checkpoint.ObjectRef(BUCKET, key, "foreign-marker")
                marker = checkpoint.ObjectVersion(SCOPE, ref, "marker", "claimed-scoped-owner", None, None, NOW, True, False)
                inventory = replace(self.inventory, objects=self.inventory.objects + (marker,))
                physical = replace(self.physical, versions=physical_rows(inventory.objects))
                self.assertEqual(checkpoint.validate_inventory(inventory, POLICY), ("old",))
                self.external_roots = ()
                with self.assertRaises(checkpoint.Refusal):
                    self.prepare(observation=self.observation(inventory=inventory, physical=physical))
                with self.assertRaises(checkpoint.Refusal):
                    self.prepare(observation=self.observation(physical=physical))
                self.external_roots = (publication.ExternalRoot(fixtures.OTHER_SCOPE, (ref,), checkpoint.digest("reviewed marker")),)
                self.prepare(observation=self.observation(physical=physical))
                with self.assertRaises(checkpoint.Refusal):
                    self.prepare(observation=self.observation(inventory=inventory, physical=physical))

    def test_reviewed_external_roots_and_shared_hold_are_exact(self):
        archive_ref = checkpoint.ObjectRef(BUCKET, "databases/retained-other/wal/one", "foreign-one")
        other_manifest_ref = checkpoint.ObjectRef(BUCKET, publication.manifest_key(fixtures.OTHER_SCOPE, "old"), "foreign-two")
        marker_ref = replace(archive_ref, version_id="foreign-marker")
        rows = (VersionObservation(archive_ref, NOW, False, False, 4),
                VersionObservation(marker_ref, NOW, True, True, None),
                VersionObservation(other_manifest_ref, NOW, True, False, 5))
        physical = replace(self.physical, versions=self.physical.versions + rows)
        root = publication.ExternalRoot(fixtures.OTHER_SCOPE, (archive_ref, marker_ref, other_manifest_ref), checkpoint.digest("reviewed root"))
        self.external_roots = (root,)
        shared = next(obj for obj in self.inventory.objects if obj.kind == "artifact")
        hold = checkpoint.Hold("shared-root", SCOPE, "external", (), (shared.ref,), ())
        inventory = replace(self.inventory, holds=(hold,))
        self.prepare(observation=self.observation(inventory=inventory, physical=physical))
        for refs in ((archive_ref, other_manifest_ref), root.refs + (shared.ref,), root.refs + (replace(archive_ref, version_id="invented"),)):
            self.external_roots = (replace(root, refs=refs),)
            with self.assertRaises(checkpoint.Refusal):
                self.prepare(observation=self.observation(inventory=inventory, physical=physical))
        self.external_roots = (root,)
        # A foreign root may not explain away a new version in a known archive.
        scoped_ref = checkpoint.ObjectRef(BUCKET, "databases/trove-archive/omitted", "foreign-three")
        self.external_roots = (replace(root, refs=root.refs + (scoped_ref,)),)
        with self.assertRaises(checkpoint.Refusal):
            self.prepare(observation=self.observation(inventory=inventory, physical=replace(physical,
                versions=physical.versions + (VersionObservation(scoped_ref, NOW, True, False, 4),))))
        self.external_roots = (root,)
        self.inventory, self.physical = inventory, physical
        self.refresh_approval()
        self.assertEqual(self.publish().published.ref.key, self.key)

    def test_delayed_approval_rechecks_expiry_and_inventory_before_put(self):
        def expire(digest):
            approval = self.approve(digest)
            self.assertEqual(self.observations, 0)
            self.pre_change = lambda _: self.observation(self.manifest.expires_at)
            return approval

        self.refuse_before_write(consume_approval=expire)
        self.assertTrue(self.approval_consumed)
        self.observations = 0
        self.approval_consumed = False

        def drift(digest):
            approval = self.approve(digest)
            self.assertEqual(self.observations, 0)
            self.pre_change = lambda obs: replace(obs, backup=replace(obs.backup, inventory=replace(obs.backup.inventory,
                uploads=(MultipartUpload("databases/trove-archive/pending", "pending", NOW),))))
            return approval

        self.refuse_before_write(consume_approval=drift)

    def test_fractional_cut_and_key_dependency_require_next_storage_second(self):
        cut = fixtures.day(10) + timedelta(microseconds=500000)
        self.manifest = replace(self.manifest, cut=cut, expires_at=cut + timedelta(days=POLICY.window_days))
        pair = replace(self.evidence.paired, cut=cut)
        self.evidence = replace(self.evidence, paired=pair)
        self.inventory = replace(self.inventory, paired_targets=self.inventory.paired_targets[:-1] + (pair,))
        self.assertEqual(self.prepare().earliest_publication_at, cut.replace(microsecond=0) + timedelta(seconds=1))
        # A new-only key created in a later fractional second advances the
        # boundary beyond the full-precision cut's own ceiling.
        key = next(key for key in self.inventory.keys if key.ref.version_id == "orphan")
        key_time = cut + timedelta(seconds=1, microseconds=100000)
        new_key = replace(key, created_at=key_time)
        binding = checkpoint.RequiredKey("source-identity", "orphan", key.ref)
        self.manifest = replace(self.manifest, required_keys=self.manifest.required_keys + (binding,))
        self.evidence = replace(self.evidence, required_keys=self.manifest.required_keys)
        self.inventory = replace(self.inventory, keys=tuple(new_key if item.ref == key.ref else item for item in self.inventory.keys))
        self.refresh_approval(key_time + timedelta(microseconds=50000))
        next_second = key_time.replace(microsecond=0) + timedelta(seconds=1)
        self.assertEqual(self.operation.earliest_publication_at, next_second)
        self.pre_change = lambda _: self.observation(key_time + timedelta(microseconds=100000))
        self.refuse_before_write()
        self.observations = 0
        self.approval_consumed = False
        self.pre_change = lambda _: self.observation(next_second)
        self.storage.created_at = next_second
        result = self.publish()
        self.assertEqual(checkpoint.validate_inventory(result.inventory, POLICY), ("new", "old"))
        self.assertEqual(self.storage.rows[0].last_modified, next_second)
        too_early = replace(result.inventory, objects=tuple(
            replace(obj, created_at=next_second - timedelta(seconds=1)) if obj.ref == result.published.ref else obj
            for obj in result.inventory.objects))
        with self.assertRaises(checkpoint.Refusal):
            checkpoint.validate_inventory(too_early, POLICY)
        # Even after a verified next-second prewrite time, an earlier S3
        # timestamp cannot pass readback or the normal full-precision validator.
        self.observations = 0
        self.approval_consumed = False
        self.storage.rows.clear()
        self.storage.calls.clear()
        self.storage.created_at = next_second - timedelta(seconds=1)
        with self.assertRaises(checkpoint.Refusal):
            self.publish()
        self.assertEqual([action for action, _ in self.storage.calls], ["put"])

    def test_missing_or_stale_storage_time_cannot_authorize_put(self):
        self.pre_change = lambda obs: replace(obs, backup=replace(obs.backup, storage_time_lower_bound=None))
        self.refuse_before_write()
        self.observations = 0
        self.approval_consumed = False
        self.pre_change = lambda obs: replace(obs, backup=replace(obs.backup, storage_time_lower_bound=NOW))
        self.refuse_before_write()

    def test_missing_owner_approval_and_exclusion_refuse_before_write(self):
        for approval in (None, True, replace(self.approval, approved_operation_digest=fixtures.GENESIS),
                         replace(self.approval, operation=replace(self.operation, key="other"))):
            self.observations = 0
            self.refuse_before_write(consume_approval=lambda _: approval)
        self.observations = 0
        self.held = replace(self.exclusion, identity="other-fence")
        self.refuse_before_write()
        self.held = self.exclusion
        sequence = iter((self.exclusion, replace(self.exclusion, identity="lost")))
        self.refuse_before_write(verify_exclusion=lambda: next(sequence))

    def test_reobserve_inventory_proof_and_manifest_drift_before_write(self):
        self.pre_change = lambda obs: replace(obs, inventory=replace(obs.inventory, writer_epoch=3))
        self.refuse_before_write()
        self.observations = 0
        self.pre_change = lambda obs: replace(obs, evidence=replace(obs.evidence, required_keys=()))
        self.refuse_before_write()
        self.observations = 0
        self.pre_change = lambda obs: replace(obs, inventory=replace(obs.inventory, observed_at=NOW),
                                              backup=replace(obs.backup, observed_at=NOW))
        self.refuse_before_write()
        self.observations = 0
        self.pre_change = lambda obs: obs
        self.refuse_before_write(manifest=replace(self.manifest, revision="b" * 40))

    def test_ambiguous_success_is_reconciled_once_and_no_second_put(self):
        self.storage.ambiguous = True
        result = self.publish()
        self.assertEqual(result.published.ref.version_id, "new-immutable-version")
        self.assertEqual([action for action, _ in self.storage.calls], ["put", "get"])
        self.assertTrue(all(stream.closed for stream in self.storage.streams))

    def test_ambiguous_absence_is_refused_without_retry(self):
        self.storage.no_create = True
        with self.assertRaises(checkpoint.Refusal):
            self.publish()
        self.assertEqual([action for action, _ in self.storage.calls], ["put"])

    def test_definitive_conditional_refusal_is_not_ambiguous_success(self):
        # Even an identical object appearing after a definitive precondition
        # failure cannot be adopted as this operation's result.
        self.storage.service_refusal = True
        with self.assertRaises(checkpoint.Refusal):
            self.publish()
        self.assertEqual([action for action, _ in self.storage.calls], ["put"])
        self.assertEqual(self.observations, 1)

    def test_failed_attempt_cannot_reuse_consumed_approval(self):
        self.storage.no_create = True
        with self.assertRaises(checkpoint.Refusal):
            self.publish()
        self.storage.no_create = False
        self.observations = 0
        with self.assertRaises(checkpoint.Refusal):
            self.publish()
        self.assertEqual([action for action, _ in self.storage.calls], ["put"])

    def test_conflicting_receipt_version_and_noncurrent_readback_refused(self):
        self.storage.response = {"VersionId": "other"}
        with self.assertRaises(checkpoint.Refusal):
            self.publish()
        self.assertEqual([action for action, _ in self.storage.calls], ["put"])
        self.storage.response = {}
        self.storage.rows.clear()
        self.storage.calls.clear()
        self.observations = 0
        self.approval_consumed = False

        def noncurrent(obs):
            row = self.storage.rows[0]
            different = replace(row, ref=replace(row.ref, version_id="later"), latest=True)
            return replace(obs, backup=replace(obs.backup, inventory=replace(obs.backup.inventory,
                versions=self.physical.versions + (replace(row, latest=False), different))))

        self.post_change = noncurrent
        with self.assertRaises(checkpoint.Refusal):
            self.publish()
        self.assertEqual([action for action, _ in self.storage.calls], ["put"])

    def test_post_observer_cannot_substitute_a_version_or_backdate_a_publication(self):
        def fabricated(obs):
            point = obs.inventory.checkpoints[-1]
            bad_ref = replace(point.ref, version_id="invented")
            objects = tuple(replace(obj, ref=bad_ref) if obj.ref == point.ref else obj for obj in obs.inventory.objects)
            return replace(obs, inventory=replace(obs.inventory, objects=objects,
                                                  checkpoints=obs.inventory.checkpoints[:-1] + (replace(point, ref=bad_ref),)))

        self.post_change = fabricated
        with self.assertRaises(checkpoint.Refusal):
            self.publish()
        self.assertEqual([action for action, _ in self.storage.calls], ["put"])
        self.observations = 0
        self.storage.calls.clear()
        self.storage.rows.clear()
        self.approval_consumed = False

        def backdated(obs):
            point = obs.inventory.checkpoints[-1]
            timestamp = self.inventory.observed_at - timedelta(days=1)
            objects = tuple(replace(obj, created_at=timestamp) if obj.ref == point.ref else obj for obj in obs.inventory.objects)
            physical = replace(obs.backup.inventory, versions=tuple(replace(row, last_modified=timestamp) if row.ref == point.ref
                                                                     else row for row in obs.backup.inventory.versions))
            return replace(obs, inventory=replace(obs.inventory, objects=objects), backup=replace(obs.backup, inventory=physical))

        self.post_change = backdated
        with self.assertRaises(checkpoint.Refusal):
            self.publish()
        self.assertEqual([action for action, _ in self.storage.calls], ["put"])

    def test_unversioned_or_unknown_current_manifest_is_never_qualified(self):
        def unknown(obs):
            row = self.storage.rows[0]
            invalid = replace(row, ref=replace(row.ref, version_id="null"))
            physical = replace(obs.backup.inventory, versions=self.physical.versions + (invalid,))
            return replace(obs, backup=replace(obs.backup, inventory=physical))

        self.post_change = unknown
        with self.assertRaises(checkpoint.Refusal):
            self.publish()
        self.assertEqual([action for action, _ in self.storage.calls], ["put"])

    def test_version_replacement_during_readback_refused_even_with_same_bytes(self):
        def changed(obs):
            if self.observations != 3:
                return obs
            point = obs.inventory.checkpoints[-1]
            ref = replace(point.ref, version_id="different-version-after-read")
            objects = tuple(replace(obj, ref=ref) if obj.ref == point.ref else obj for obj in obs.inventory.objects)
            physical = replace(obs.backup.inventory, versions=tuple(replace(row, ref=ref) if row.ref == point.ref else row
                                                                     for row in obs.backup.inventory.versions))
            inventory = replace(obs.inventory, objects=objects, checkpoints=obs.inventory.checkpoints[:-1] + (replace(point, ref=ref),))
            return replace(obs, inventory=inventory, backup=replace(obs.backup, inventory=physical))

        self.post_change = changed
        with self.assertRaises(checkpoint.Refusal):
            self.publish()
        self.assertEqual([action for action, _ in self.storage.calls], ["put", "get"])

    def test_exact_raw_readback_and_post_observation_required(self):
        raw = checkpoint.canonical_bytes(self.manifest)
        self.storage.get_override = {"Body": BytesIO(raw[:-1] + b"!")}
        with self.assertRaises(checkpoint.Refusal):
            self.publish()
        self.assertTrue(self.storage.get_override["Body"].closed)
        self.storage.get_override = {}
        self.storage.rows.clear()
        self.storage.calls.clear()
        self.observations = 0
        self.approval_consumed = False

        def key_drift(obs):
            if self.observations == 3:
                return replace(obs, inventory=replace(obs.inventory, keys=obs.inventory.keys[:-1]))
            return obs

        self.post_change = key_drift
        with self.assertRaises(checkpoint.Refusal):
            self.publish()
        self.assertEqual([action for action, _ in self.storage.calls], ["put", "get"])


if __name__ == "__main__":
    unittest.main()
