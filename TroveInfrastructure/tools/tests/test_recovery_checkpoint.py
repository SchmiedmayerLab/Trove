# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Synthetic, offline recovery inventories and exact pruning decisions."""

from dataclasses import replace
from datetime import datetime, timedelta, timezone
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import recovery_checkpoint as checkpoint  # noqa: E402


DAY = datetime(2026, 1, 1, tzinfo=timezone.utc)
POLICY = checkpoint.RetentionPolicy(14)
SCOPE = checkpoint.Scope("11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222")
OTHER_SCOPE = replace(SCOPE, generation="33333333-3333-4333-8333-333333333333")
SEGMENT = 16 * 1024 * 1024
GENESIS = checkpoint.digest("synthetic genesis")


def day(number):
    return DAY + timedelta(days=number)


def content(name):
    return checkpoint.Content(len(name), checkpoint.digest(name), "application/octet-stream",
                              (checkpoint.Metadata("fixture", "synthetic"), checkpoint.Metadata("format", "one")))


def version(kind, name, owner, created=0, *, version_id="v1", latest=True, active=False, logical_key=None):
    return checkpoint.ObjectVersion(SCOPE, checkpoint.ObjectRef("fixture-bucket", name, version_id), kind,
                                    owner, logical_key, None if kind == "marker" else content(name),
                                    day(created), latest, active)


def archive_fixture(database, system, *, branched=False):
    name = database + "-archive"
    base = version("base", name + "/base", name)
    wal = []
    objects = [base]
    positions = [(1, 0), (1, 1), (1, 2), (1, 3)]
    histories = ()
    if branched:
        history = version("history", name + "/history-2", name)
        histories = (checkpoint.TimelineHistory(2, 1, SEGMENT + 100, history.ref),)
        objects.append(history)
        positions = [(1, 0), (1, 1), (2, 1), (2, 2), (2, 3)]
    for timeline, number in positions:
        obj = version("wal", f"{name}/wal-{timeline}-{number}", name)
        objects.append(obj)
        wal.append(checkpoint.WalSegment(timeline, number, obj.ref))
    backup = checkpoint.BaseBackup("base-1", 1, 4, SEGMENT // 2, day(0), True, (base.ref,))
    archive = checkpoint.Archive(SCOPE, database, system, name, SEGMENT, False, histories, (backup,), tuple(wal))
    return archive, tuple(objects)


def artifact(obj):
    return checkpoint.Artifact(obj.logical_key, obj.owner, obj.ref, obj.content)


def manifest_version(manifest, ref=None):
    obj = version("manifest", "manifests/" + manifest.attempt, manifest.attempt)
    content = checkpoint.Content(len(checkpoint.canonical_bytes(manifest)), checkpoint.digest(manifest), "application/json", ())
    return replace(obj, ref=ref or obj.ref, created_at=manifest.cut, content=content)


class Fixture:
    def __init__(self, *, branched=False):
        trove, trove_objects = archive_fixture("trove", 1234, branched=branched)
        keycloak, realm_objects = archive_fixture("keycloak", 5678, branched=branched)
        self.shared = version("artifact", "shared", "owner-one", logical_key="shared-logical")
        self.old = version("artifact", "old", "owner-one", logical_key="old-logical")
        self.young = version("artifact", "young", "owner-two", created=9, logical_key="young-logical")
        self.orphan = version("artifact", "orphan", "owner-two", logical_key="orphan-logical")
        self.old_key = checkpoint.KeyVersion(SCOPE, checkpoint.KeyRef("fixture-ring", "old"), day(0),
                                             (checkpoint.KeyIdentity("source-identity", "old"),), False, True, False)
        self.shared_key = replace(self.old_key, ref=checkpoint.KeyRef("fixture-ring", "shared"),
                                  identities=(checkpoint.KeyIdentity("source-identity", "shared"),), active=True)
        self.orphan_key = replace(self.old_key, ref=checkpoint.KeyRef("fixture-ring", "orphan"),
                                  identities=(checkpoint.KeyIdentity("source-identity", "orphan"),), retirement_ready=True)
        self.receipts = (
            checkpoint.JournalReceipt(1, 1, checkpoint.digest("reservation 1"), checkpoint.digest("result 1")),
            checkpoint.JournalReceipt(2, 2, checkpoint.digest("reservation 2"), checkpoint.digest("result 2")),
        )
        objects = trove_objects + realm_objects + (self.shared, self.old, self.young, self.orphan)
        self.archives = (trove, keycloak)
        self.points = []
        self.realm_observations = []
        self.paired_targets = []
        for attempt, cut, epoch, artifacts, keys in (
            ("old", 0, 1, (self.shared, self.old), (self.shared_key, self.old_key)),
            ("new", 10, 2, (self.shared, self.young), (self.shared_key,)),
        ):
            databases = []
            for archive in self.archives:
                target = checkpoint.DatabaseTarget(archive.database, archive.system_identifier, archive.server_name,
                                                   "base-1", 2 if branched else 1, f"restore-{attempt}",
                                                   2 * SEGMENT + 10 + epoch, "schema-1", "18.7",
                                                   "2.32.3" if archive.database == "trove" else None)
                databases.append(checkpoint.DatabaseCheckpoint(
                    target, checkpoint.database_inventory_digest(target, archive, objects, day(cut), day(14))))
            self.paired_targets.append(checkpoint.PairedTargetObservation(
                SCOPE, attempt, epoch, day(cut), databases[0].target, databases[1].target))
            journal = checkpoint.JournalCheckpoint(GENESIS, epoch, epoch,
                                                  checkpoint.journal_receipt_digest(GENESIS, self.receipts[:epoch]), epoch)
            self.realm_observations.append(checkpoint.RealmObservation(attempt, epoch, epoch, epoch))
            manifest = checkpoint.Manifest(
                1, SCOPE, epoch, attempt, day(cut), day(cut + POLICY.window_days), "a" * 40,
                tuple(checkpoint.ImageDigest(component, checkpoint.digest(component)) for component in checkpoint.IMAGES),
                tuple(databases), tuple(artifact(obj) for obj in artifacts),
                tuple(checkpoint.RequiredKey("source-identity", key.ref.version_id, key.ref) for key in keys),
                journal, True)
            final = manifest_version(manifest)
            self.points.append(checkpoint.PublishedCheckpoint(manifest, final.ref))
            objects += (final,)
        self.inventory = checkpoint.Inventory(
            SCOPE, 2, day(14), True, True, objects, (self.old_key, self.shared_key, self.orphan_key),
            self.archives, tuple(self.points), tuple(self.paired_targets), (),
            checkpoint.JournalInventory(SCOPE, GENESIS, 2, self.receipts, 2, tuple(self.realm_observations)))

    def with_manifest(self, index=0, **changes):
        point = self.points[index]
        manifest = replace(point.manifest, **changes)
        changed = replace(point, manifest=manifest)
        return replace(self.inventory,
                       checkpoints=tuple(changed if other.ref == point.ref else other for other in self.inventory.checkpoints),
                       objects=tuple(manifest_version(manifest, point.ref) if obj.ref == point.ref else obj
                                     for obj in self.inventory.objects))

    def with_object(self, original, **changes):
        return replace(self.inventory, objects=tuple(replace(obj, **changes) if obj.ref == original.ref else obj
                                                     for obj in self.inventory.objects))

    def with_archive(self, index=0, **changes):
        archives = list(self.archives)
        archives[index] = replace(archives[index], **changes)
        return replace(self.inventory, archives=tuple(archives))


class RecoveryCheckpointTests(unittest.TestCase):
    def setUp(self):
        self.f = Fixture()
        self.inventory = self.f.inventory

    def test_planner_requires_the_applied_bounded_window(self):
        parse = checkpoint.RetentionPolicy.from_recovery_policy
        self.assertEqual(parse({"mode": "bounded", "window_days": 21}), checkpoint.RetentionPolicy(21))
        for policy in (None, {}, {"mode": "disposable", "window_days": None},
                       {"mode": "disposable", "window_days": 14}, {"mode": "bounded"},
                       {"mode": "bounded", "window_days": 14, "prune": True}):
            with self.subTest(policy=policy), self.assertRaises(checkpoint.Refusal):
                parse(policy)
        for days in (None, False, True, 0, -1, 1.5, "14", 1000000000):
            with self.subTest(days=days), self.assertRaises(checkpoint.Refusal):
                parse({"mode": "bounded", "window_days": days})

    def plan(self, inventory=None):
        return checkpoint.plan_pruning(inventory or self.inventory, POLICY)

    def refuse(self, inventory, pattern):
        with self.assertRaisesRegex(checkpoint.Refusal, pattern):
            self.plan(inventory)

    def changed_target(self, **changes):
        databases = self.f.points[0].manifest.databases
        return self.f.with_manifest(databases=(replace(databases[0], target=replace(databases[0].target, **changes)),
                                               databases[1]))

    def test_exact_expiry_and_reachable_versions(self):
        plan = self.plan()
        self.assertEqual(plan.usable_points, ("new",))
        self.assertEqual(plan.retained_points, ("new",))
        self.assertEqual({item.ref for item in plan.retire_manifests}, {self.f.points[0].ref})
        extra_wal = {archive.wal[-1].ref for archive in self.f.archives}
        self.assertEqual({item.ref for item in plan.delete_versions}, {self.f.old.ref, self.f.orphan.ref} | extra_wal)
        self.assertIn(self.f.shared.ref, {item.ref for item in plan.retained_versions})
        self.assertEqual(plan.key_pin_candidates, ())
        self.assertIn(self.f.shared_key.ref, {item.ref for item in plan.retained_key_versions})
        self.assertIn(self.f.old_key.ref, {item.ref for item in plan.retained_key_versions})
        before = self.plan(replace(self.inventory, observed_at=day(14) - timedelta(microseconds=1)))
        self.assertEqual(before.usable_points, ("new", "old"))
        self.assertEqual(before.retire_manifests, ())
        self.assertEqual(before.delete_versions, ())

    def test_expired_point_with_young_manifest_keeps_dependencies_until_retirement(self):
        final = next(obj for obj in self.inventory.objects if obj.ref == self.f.points[0].ref)
        plan = self.plan(self.f.with_object(final, created_at=day(1)))
        self.assertEqual(plan.usable_points, ("new",))
        self.assertEqual(plan.retained_points, ("new", "old"))
        self.assertEqual(plan.retire_manifests, ())
        self.assertNotIn(self.f.old.ref, {item.ref for item in plan.delete_versions})

    def test_plan_is_deterministic_and_does_not_mutate_inputs(self):
        original = checkpoint.canonical_bytes(self.inventory)
        plan = self.plan()
        reordered = replace(self.inventory, objects=tuple(reversed(self.inventory.objects)),
                            archives=tuple(replace(archive, wal=tuple(reversed(archive.wal))) for archive in self.inventory.archives),
                            checkpoints=tuple(reversed(self.inventory.checkpoints)),
                            paired_targets=tuple(reversed(self.inventory.paired_targets)),
                            journal=replace(self.inventory.journal, receipts=tuple(reversed(self.f.receipts))))
        self.assertEqual(plan, self.plan(reordered))
        self.assertEqual(checkpoint.canonical_bytes(self.inventory), original)
        checkpoint.verify_plan(plan, replace(reordered, observed_at=day(14) + timedelta(seconds=1)), POLICY)

    def test_restore_and_attempt_holds_retain_exact_dependencies(self):
        hold = checkpoint.Hold("restore-one", SCOPE, "restore", ("old",), (), ())
        attempt = checkpoint.Hold("copying", SCOPE, "attempt", (), (self.f.orphan.ref,), (self.f.orphan_key.ref,))
        plan = self.plan(replace(self.inventory, holds=(hold, attempt)))
        self.assertEqual(plan.usable_points, ("new",))
        self.assertEqual(plan.retained_points, ("new", "old"))
        self.assertEqual(plan.retire_manifests, ())
        self.assertEqual({item.ref for item in plan.delete_versions}, {archive.wal[-1].ref for archive in self.f.archives})
        self.assertEqual(plan.key_pin_candidates, ())

    def test_expired_last_copy_requires_explicit_hold(self):
        expired = replace(self.inventory, observed_at=day(24))
        self.refuse(expired, "fallback")
        held = checkpoint.Hold("preserve-last", SCOPE, "active", ("new",), (), ())
        plan = self.plan(replace(expired, holds=(held,)))
        self.assertEqual(plan.usable_points, ())
        self.assertEqual(plan.retained_points, ("new",))
        self.assertEqual({item.ref for item in plan.retire_manifests}, {self.f.points[0].ref})

    def test_active_archive_and_object_are_retained(self):
        active = replace(self.f.archives[0], active=True)
        objects = tuple(replace(obj, active=True) if obj.ref == self.f.orphan.ref else obj for obj in self.inventory.objects)
        plan = self.plan(replace(self.inventory, archives=(active, self.f.archives[1]), objects=objects))
        self.assertNotIn(active.wal[-1].ref, {item.ref for item in plan.delete_versions})
        self.assertNotIn(self.f.orphan.ref, {item.ref for item in plan.delete_versions})

    def test_versions_and_markers_never_expose_older_data(self):
        previous = replace(self.f.orphan, ref=replace(self.f.orphan.ref, version_id="previous"), latest=False)
        plan = self.plan(replace(self.inventory, objects=self.inventory.objects + (previous,)))
        self.assertIn(previous.ref, {item.ref for item in plan.delete_versions})
        self.assertNotIn(self.f.orphan.ref, {item.ref for item in plan.delete_versions})
        marker = replace(self.f.orphan, ref=replace(self.f.orphan.ref, version_id="marker"),
                         kind="marker", logical_key=None, content=None)
        marked = self.f.with_object(self.f.orphan, latest=False)
        plan = self.plan(replace(marked, objects=marked.objects + (marker,)))
        self.assertIn(self.f.orphan.ref, {item.ref for item in plan.delete_versions})
        self.assertNotIn(marker.ref, {item.ref for item in plan.delete_versions})

    def test_version_listing_rejects_newer_noncurrent_data_and_markers(self):
        latest = self.f.orphan
        newer = replace(latest, ref=replace(latest.ref, version_id="newer"), latest=False, created_at=day(1))
        self.refuse(replace(self.inventory, objects=self.inventory.objects + (newer,)), "version ordering")
        newer_marker = replace(newer, kind="marker", logical_key=None, content=None)
        self.refuse(replace(self.inventory, objects=self.inventory.objects + (newer_marker,)), "version ordering")

        # Equal timestamps do not disambiguate version order; accept the latest
        # flag and keep that version while the older version still exists.
        tied = replace(newer, created_at=latest.created_at)
        plan = self.plan(replace(self.inventory, objects=self.inventory.objects + (tied,)))
        self.assertIn(tied.ref, {decision.ref for decision in plan.delete_versions})
        self.assertIn(latest.ref, {decision.ref for decision in plan.retained_versions})

    def test_swapped_keycloak_targets_from_two_valid_points_are_refused(self):
        old, new = self.f.points
        old_database, old_realm = old.manifest.databases
        new_database, new_realm = new.manifest.databases
        # Both original points are valid, and swapping the targets preserves
        # unique restore names, valid individual archive digests and readback.
        self.assertEqual(checkpoint.validate_inventory(self.inventory, POLICY), ("new", "old"))
        changed_old = self.f.with_manifest(databases=(old_database, new_realm))
        changed_new = self.f.with_manifest(index=1, databases=(new_database, old_realm))
        new_final = next(obj for obj in changed_new.objects if obj.ref == new.ref)
        swapped = replace(changed_old,
                          checkpoints=(changed_old.checkpoints[0], changed_new.checkpoints[1]),
                          objects=tuple(new_final if obj.ref == new.ref else obj for obj in changed_old.objects))
        self.refuse(swapped, "paired database target observation mismatch")

    def test_independent_pair_must_match_attempt_epoch_cut_and_scope(self):
        old, new = self.f.paired_targets
        self.refuse(replace(self.inventory, paired_targets=(new,)), "paired database target observation mismatch")
        for changed in (replace(old, cut=day(1)), replace(old, writer_epoch=2),
                        replace(old, attempt="another-attempt")):
            with self.subTest(changed=changed):
                self.refuse(replace(self.inventory, paired_targets=(changed, new)), "paired database target observation mismatch")
        self.refuse(replace(self.inventory, paired_targets=(replace(old, scope=OTHER_SCOPE), new)), "generation")
        self.refuse(replace(self.inventory, paired_targets=(old, old, new)), "Duplicate")
        self.refuse(replace(self.inventory, paired_targets=(replace(old, keycloak=new.keycloak), new)),
                    "Duplicate database restore point")

    def test_swapped_clusters_and_wrong_ancestry(self):
        archive = self.f.archives[1]
        self.refuse(self.changed_target(archive_server=archive.server_name, system_identifier=archive.system_identifier),
                    "lineage")
        self.refuse(self.changed_target(timeline=9), "timeline")
        base = self.f.archives[0].bases[0]
        self.refuse(self.f.with_archive(bases=(replace(base, end_lsn=3 * SEGMENT),)), "boundary")

    def test_wal_gap_and_content_change(self):
        archive = self.f.archives[0]
        missing = archive.wal[1]
        broken = self.f.with_archive(wal=tuple(segment for segment in archive.wal if segment != missing))
        broken = replace(broken, objects=tuple(obj for obj in broken.objects if obj.ref != missing.ref))
        self.refuse(broken, "Missing WAL")
        obj = next(obj for obj in self.inventory.objects if obj.ref == missing.ref)
        self.refuse(self.f.with_object(obj, content=replace(obj.content, sha256=checkpoint.digest("changed"))), "digest mismatch")

    def test_timeline_fork_requires_both_sides_and_history(self):
        fixture = Fixture(branched=True)
        plan = self.plan(fixture.inventory)
        archive = fixture.archives[0]
        kept = {item.ref for item in plan.retained_versions}
        self.assertIn(archive.histories[0].ref, kept)
        self.assertIn(archive.wal[1].ref, kept)  # Parent segment containing the fork.
        self.assertIn(archive.wal[2].ref, kept)  # Child segment containing the fork.
        gap = fixture.with_archive(wal=tuple(segment for segment in archive.wal if segment != archive.wal[2]))
        self.refuse(replace(gap, objects=tuple(obj for obj in gap.objects if obj.ref != archive.wal[2].ref)), "Missing WAL")
        missing_history = fixture.with_archive(histories=())
        self.refuse(missing_history, "timeline")

    def test_archive_position_at_segment_boundary_requires_target_segment(self):
        fixture = Fixture()
        databases = fixture.points[0].manifest.databases
        target = replace(databases[0].target, target_lsn=2 * SEGMENT)
        archive = fixture.archives[0]
        proof = checkpoint.database_inventory_digest(target, archive, fixture.inventory.objects, day(0), day(14))
        changed = fixture.with_manifest(databases=(checkpoint.DatabaseCheckpoint(target, proof), databases[1]))
        # Deliberately observe the new target independently as well.
        old, new = fixture.paired_targets
        changed = replace(changed, paired_targets=(replace(old, trove=target), new))
        self.assertEqual(checkpoint.validate_inventory(changed, POLICY), ("new", "old"))
        missing = archive.wal[2]
        changed = replace(changed, archives=(replace(archive, wal=archive.wal[:2] + archive.wal[3:]), fixture.archives[1]),
                          objects=tuple(obj for obj in changed.objects if obj.ref != missing.ref))
        self.refuse(changed, "Missing WAL")

    def test_artifact_identity_size_digest_and_metadata(self):
        manifest = self.f.points[0].manifest
        self.refuse(self.f.with_manifest(artifacts=manifest.artifacts + (manifest.artifacts[0],)), "Duplicate")
        self.refuse(self.f.with_object(self.f.shared, owner="different-owner"), "ownership")
        for altered in (replace(self.f.shared.content, size=1000),
                        replace(self.f.shared.content, sha256=checkpoint.digest("different bytes")),
                        replace(self.f.shared.content, metadata=(checkpoint.Metadata("fixture", "different"),)),
                        replace(self.f.shared.content, content_type="text/plain")):
            with self.subTest(altered=altered):
                self.refuse(self.f.with_object(self.f.shared, content=altered), "metadata or logical key mismatch")
        self.refuse(self.f.with_object(self.f.shared, logical_key="wrong-logical-key"), "logical key mismatch")

    def test_missing_key_or_pin_and_duplicate_key_bindings(self):
        self.refuse(replace(self.inventory, keys=tuple(key for key in self.inventory.keys if key != self.f.old_key)), "key version")
        keys = tuple(replace(key, pinned=False) if key == self.f.old_key else key for key in self.inventory.keys)
        self.refuse(replace(self.inventory, keys=keys), "retention pin")
        manifest = self.f.points[0].manifest
        self.refuse(self.f.with_manifest(required_keys=manifest.required_keys + (manifest.required_keys[0],)), "Duplicate")

    def test_missing_base_and_artifact_and_unversioned_reference(self):
        base = self.f.archives[0].bases[0]
        self.refuse(self.f.with_archive(bases=(replace(base, complete=False),)), "Incomplete")
        self.refuse(self.changed_target(base_id="missing"), "predecessor")
        self.refuse(self.changed_target(postgres_version="unknown"), "engine version")
        self.refuse(replace(self.inventory, objects=tuple(obj for obj in self.inventory.objects if obj != self.f.old)),
                    "Missing object")
        self.refuse(self.f.with_object(self.f.old, ref=replace(self.f.old.ref, version_id="null")), "Unversioned")

    def test_ring_version_can_bind_multiple_distinct_logical_keys(self):
        manifest = self.f.points[0].manifest
        identities = self.f.shared_key.identities + (checkpoint.KeyIdentity("inference", "second-key"),)
        keys = tuple(replace(key, identities=identities) if key == self.f.shared_key else key for key in self.inventory.keys)
        manifest_inventory = self.f.with_manifest(required_keys=manifest.required_keys + (
            checkpoint.RequiredKey("inference", "second-key", self.f.shared_key.ref),))
        self.assertEqual(checkpoint.validate_inventory(replace(manifest_inventory, keys=keys), POLICY), ("new", "old"))

    def test_wrong_logical_key_and_late_dependency_are_refused(self):
        manifest = self.f.points[0].manifest
        bindings = (replace(manifest.required_keys[0], ref=self.f.old_key.ref), manifest.required_keys[1])
        self.refuse(self.f.with_manifest(required_keys=bindings), "logical key")
        self.refuse(self.f.with_object(self.f.old, created_at=day(1)), "after final manifest")
        keys = tuple(replace(key, created_at=day(1)) if key == self.f.old_key else key for key in self.inventory.keys)
        self.refuse(replace(self.inventory, keys=keys), "after final manifest")

    def test_journal_prefix_epoch_and_independent_realm(self):
        journal = self.inventory.journal
        self.refuse(replace(self.inventory, journal=replace(journal, reserved_through=3)), "pending journal")
        wrong_receipt = replace(self.f.receipts[1], sequence=3)
        self.refuse(replace(self.inventory, journal=replace(journal, receipts=(self.f.receipts[0], wrong_receipt))), "Journal gap")
        manifest = self.f.points[0].manifest
        self.refuse(self.f.with_manifest(journal=replace(manifest.journal, receipt_digest=checkpoint.digest("wrong"))), "receipt mismatch")
        self.refuse(self.f.with_manifest(journal=replace(manifest.journal, reserved_through=2)), "pending checkpoint")
        self.refuse(self.f.with_manifest(journal=replace(manifest.journal, realm_authority_revision=2)), "realm observation")

    def test_partial_listing_and_cross_scope_are_refused(self):
        for field in ("complete", "shared_roots_complete"):
            self.refuse(replace(self.inventory, **{field: False}), "Partial inventory")
        self.refuse(self.f.with_object(self.f.shared, scope=OTHER_SCOPE), "generation")
        self.refuse(self.f.with_manifest(scope=OTHER_SCOPE), "generation")
        self.refuse(self.f.with_archive(scope=OTHER_SCOPE), "generation")
        hold = checkpoint.Hold("cross-scope", OTHER_SCOPE, "active", (), (self.f.shared.ref,), ())
        self.refuse(replace(self.inventory, holds=(hold,)), "generation")
        self.refuse(self.f.with_object(self.f.shared, latest=False), "latest-version")

    def test_interrupted_publication_and_incomplete_points_are_refused(self):
        self.refuse(self.f.with_manifest(inventories_verified=False), "not verified")
        self.refuse(replace(self.inventory, checkpoints=self.inventory.checkpoints[1:]), "Unaccounted final manifest")
        self.refuse(replace(self.inventory, objects=tuple(obj for obj in self.inventory.objects if obj.ref != self.f.points[0].ref)),
                    "Missing object")
        final = next(obj for obj in self.inventory.objects if obj.ref == self.f.points[0].ref)
        self.refuse(self.f.with_object(final, content=replace(final.content, sha256=checkpoint.digest("different manifest"))), "readback")
        self.refuse(self.f.with_manifest(databases=self.f.points[0].manifest.databases[:1]), "pair")
        self.refuse(self.f.with_manifest(images=self.f.points[0].manifest.images[:3]), "four image")
        self.refuse(self.f.with_manifest(expires_at=day(13)), "expiry")

    def test_duplicate_inventory_and_unknown_archive_are_refused(self):
        self.refuse(replace(self.inventory, objects=self.inventory.objects + (self.f.shared,)), "Duplicate")
        self.refuse(replace(self.inventory, keys=self.inventory.keys + (self.f.old_key,)), "Duplicate")
        self.refuse(self.f.with_archive(wal=self.f.archives[0].wal + (self.f.archives[0].wal[0],)), "Duplicate")
        obj = version("wal", "unaccounted-wal", self.f.archives[0].server_name)
        self.refuse(replace(self.inventory, objects=self.inventory.objects + (obj,)), "Unclassified archive")

    def test_strict_types_and_utc(self):
        self.refuse(self.f.with_manifest(format_version=True), "Integer")
        self.refuse(self.f.with_manifest(writer_epoch=3), "Integer")
        point = self.f.points[0]
        naive = replace(point, manifest=replace(point.manifest, cut=DAY.replace(tzinfo=None)))
        self.refuse(replace(self.inventory, checkpoints=(naive, self.f.points[1])), "UTC")
        self.refuse(self.f.with_manifest(revision="a" * 12), "revision")
        self.refuse(self.f.with_object(self.f.shared, content=replace(self.f.shared.content, size=True)), "Integer")
        self.refuse(replace(self.inventory, complete=1), "Partial")
        self.refuse(replace(self.inventory, objects=list(self.inventory.objects)), "immutable collection")

    def test_fresh_plan_rejects_drift_policy_expiry_and_altered_decisions(self):
        plan = self.plan()
        observed = day(14) + timedelta(seconds=1)
        hold = checkpoint.Hold("restore-old", SCOPE, "restore", ("old",), (), ())
        with self.assertRaisesRegex(checkpoint.Refusal, "Stale"):
            checkpoint.verify_plan(plan, replace(self.inventory, observed_at=observed, holds=(hold,)), POLICY)
        late = version("artifact", "late-copy", "owner-one", created=14, logical_key="late")
        with self.assertRaisesRegex(checkpoint.Refusal, "Stale"):
            checkpoint.verify_plan(plan, replace(self.inventory, observed_at=observed,
                                                 objects=self.inventory.objects + (late,)), POLICY)
        later = replace(late, created_at=observed)
        with self.assertRaisesRegex(checkpoint.Refusal, "Stale"):
            checkpoint.verify_plan(plan, replace(self.inventory, observed_at=observed,
                                                 objects=self.inventory.objects + (later,)), POLICY)
        with self.assertRaisesRegex(checkpoint.Refusal, "expiry"):
            checkpoint.verify_plan(plan, replace(self.inventory, observed_at=observed), checkpoint.RetentionPolicy(15))
        with self.assertRaisesRegex(checkpoint.Refusal, "new inventory"):
            checkpoint.verify_plan(plan, self.inventory, POLICY)
        with self.assertRaisesRegex(checkpoint.Refusal, "Stale"):
            checkpoint.verify_plan(replace(plan, delete_versions=()), replace(self.inventory, observed_at=observed), POLICY)
        young = replace(self.inventory, observed_at=day(14) - timedelta(seconds=1))
        with self.assertRaisesRegex(checkpoint.Refusal, "Stale"):
            checkpoint.verify_plan(self.plan(young), self.inventory, POLICY)

    def test_verify_plan_rejects_backdated_timestamp_even_with_same_decisions(self):
        original_time = day(14) + timedelta(minutes=5)
        later = replace(self.inventory, observed_at=original_time)
        plan = self.plan(later)
        earlier = self.plan(replace(later, observed_at=original_time - timedelta(seconds=1)))
        self.assertNotEqual(plan.inventory_digest, earlier.inventory_digest)
        self.assertEqual(plan, replace(earlier, inventory_digest=plan.inventory_digest, observed_at=original_time))
        fresh = replace(self.inventory, observed_at=original_time + timedelta(seconds=1))
        checkpoint.verify_plan(plan, fresh, POLICY)
        with self.assertRaisesRegex(checkpoint.Refusal, "Stale"):
            checkpoint.verify_plan(replace(plan, observed_at=earlier.observed_at), fresh, POLICY)

    def test_verify_plan_recomputes_original_eligibility_across_expiry_boundary(self):
        plan = self.plan()
        earlier = self.plan(replace(self.inventory, observed_at=day(14) - timedelta(seconds=1)))
        fresh = replace(self.inventory, observed_at=day(14) + timedelta(seconds=1))
        # Even changing the digest to match the backdated inventory cannot make
        # later expiry decisions valid at the earlier observation.
        backdated = replace(plan, observed_at=earlier.observed_at, inventory_digest=earlier.inventory_digest)
        with self.assertRaisesRegex(checkpoint.Refusal, "Stale"):
            checkpoint.verify_plan(backdated, fresh, POLICY)
        with self.assertRaisesRegex(checkpoint.Refusal, "Stale"):
            checkpoint.verify_plan(earlier, fresh, POLICY)

    def test_interrupted_deletion_requires_new_inventory_and_pin_phase(self):
        plan = self.plan()
        # After retiring a manifest, a new consistent catalog can account for
        # the remaining old objects. Never reuse the earlier plan.
        retired = self.f.points[0]
        partial = replace(self.inventory, observed_at=day(15), checkpoints=(self.f.points[1],),
                          objects=tuple(obj for obj in self.inventory.objects if obj.ref != retired.ref))
        with self.assertRaisesRegex(checkpoint.Refusal, "Stale"):
            checkpoint.verify_plan(plan, partial, POLICY)
        fresh_plan = self.plan(partial)
        self.assertIn(self.f.old.ref, {item.ref for item in fresh_plan.delete_versions})
        self.assertEqual(fresh_plan.key_pin_candidates, ())
        removed = {item.ref for item in fresh_plan.delete_versions}
        reconciled = replace(partial, observed_at=day(16),
                             objects=tuple(obj for obj in partial.objects if obj.ref not in removed),
                             archives=tuple(replace(archive, wal=tuple(segment for segment in archive.wal if segment.ref not in removed))
                                            for archive in partial.archives))
        complete = self.plan(reconciled)
        self.assertEqual(complete.delete_versions, ())
        self.assertEqual({item.ref for item in complete.key_pin_candidates}, {self.f.orphan_key.ref})
        self.assertNotIn(self.f.old_key.ref, {item.ref for item in complete.key_pin_candidates})


if __name__ == "__main__":
    unittest.main()
