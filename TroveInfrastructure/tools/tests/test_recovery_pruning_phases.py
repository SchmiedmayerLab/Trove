# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

from dataclasses import replace
from datetime import timedelta
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import recovery_checkpoint as checkpoint  # noqa: E402
import recovery_checkpoint_publication as publication  # noqa: E402
import recovery_pruning_phases as pruning  # noqa: E402
from recovery_inventory import BackupInventory, MultipartUpload, VersionObservation  # noqa: E402
from test_recovery_checkpoint_publication import ACCOUNT, BUCKET, NOW, POLICY, SCOPE, physical_rows, published_fixture  # noqa: E402
from test_recovery_checkpoint import OTHER_SCOPE  # noqa: E402


class PruningPhaseTests(unittest.TestCase):
    def setUp(self):
        self.fixture = published_fixture()
        self.inventory = self.fixture.inventory
        self.exclusion = publication.Exclusion(SCOPE, "synthetic-pruning-exclusion")
        self.lineage = None

    def observation(self, inventory=None, *, at=NOW, physical=None, external=()):
        inventory = replace(inventory if inventory is not None else self.inventory, observed_at=at)
        backup = physical if physical is not None else BackupInventory("dev", ACCOUNT, "us-west-2", BUCKET,
                                                                       physical_rows(inventory.objects), ())
        return pruning.PruningObservation(inventory, publication.BackupObservation(self.exclusion, at, backup, external),
                                          pruning.AppliedPolicy(self.exclusion, at, "bounded", POLICY.window_days))

    def approval(self, review):
        return pruning.PhaseApproval(review, checkpoint.digest(review))

    def read_lineage(self, exclusion):
        self.assertEqual(exclusion, self.exclusion)
        return self.lineage

    def approve_baseline(self, observation):
        anchor = pruning.review_baseline(observation, POLICY)
        self.lineage = pruning.RecoveryBaseline(anchor, checkpoint.digest(anchor))

    def review(self, observation=None):
        return pruning.review_phase(observation or self.observation(), POLICY, read_lineage=self.read_lineage)

    def verify(self, review, fresh, **changes):
        parameters = dict(observe=lambda: fresh, read_approval=lambda _: self.approval(review),
                          verify_exclusion=lambda: self.exclusion, read_lineage=self.read_lineage)
        return pruning.verify_phase(review, POLICY, **(parameters | changes))

    def reconcile(self, verified, after, **changes):
        parameters = dict(observe=lambda: after, verify_exclusion=lambda: self.exclusion, read_lineage=self.read_lineage)
        return pruning.reconcile_phase(verified, POLICY, **(parameters | changes))

    def manifests_retired(self):
        ref = self.fixture.points[0].ref
        return replace(self.inventory, checkpoints=(self.fixture.points[1],),
                       objects=tuple(obj for obj in self.inventory.objects if obj.ref != ref))

    def versions_retired(self, prior):
        refs = {self.fixture.old.ref, self.fixture.orphan.ref, *(archive.wal[-1].ref for archive in prior.archives)}
        return replace(prior, objects=tuple(obj for obj in prior.objects if obj.ref not in refs),
                       archives=tuple(replace(archive, wal=archive.wal[:-1]) for archive in prior.archives))

    def test_exact_manifest_then_versions_then_key_pin_with_fresh_review_each_time(self):
        first = self.review()
        self.assertEqual(first.phase, "retire-manifests")
        self.assertEqual(first.object_refs, (self.fixture.points[0].ref,))
        self.assertTrue(first.plan.delete_versions)
        self.assertEqual(first.key_refs, ())
        before = self.observation(at=NOW + timedelta(seconds=1))
        verified = self.verify(first, before)
        retired = self.observation(self.manifests_retired(), at=NOW + timedelta(seconds=2))
        receipt = self.reconcile(verified, retired)
        self.assertEqual(receipt.review_digest, checkpoint.digest(first))
        self.assertEqual(receipt.before_digest, checkpoint.digest(before))
        self.assertEqual(receipt.after_digest, checkpoint.digest(retired))
        with self.assertRaises(checkpoint.Refusal):
            self.verify(first, retired)

        self.lineage = receipt
        second = self.review(retired)
        self.assertEqual(second.phase, "retire-versions")
        self.assertEqual(set(second.object_refs), {self.fixture.old.ref, self.fixture.orphan.ref,
                                                  *(archive.wal[-1].ref for archive in self.fixture.archives)})
        self.assertEqual(second.key_refs, ())
        verified = self.verify(second, self.observation(retired.inventory, at=NOW + timedelta(seconds=3)))
        cleaned = self.observation(self.versions_retired(retired.inventory), at=NOW + timedelta(seconds=4))
        self.lineage = self.reconcile(verified, cleaned)
        self.assertEqual(cleaned.inventory.keys, self.inventory.keys)

        third = self.review(cleaned)
        self.assertEqual(third.phase, "release-key-pins")
        self.assertEqual(third.object_refs, ())
        self.assertEqual(third.key_refs, (self.fixture.orphan_key.ref,))
        verified = self.verify(third, self.observation(cleaned.inventory, at=NOW + timedelta(seconds=5)))
        keys = tuple(replace(key, pinned=False) if key.ref == self.fixture.orphan_key.ref else key
                     for key in cleaned.inventory.keys)
        final = self.observation(replace(cleaned.inventory, keys=keys), at=NOW + timedelta(seconds=6))
        self.reconcile(verified, final)
        self.assertEqual(final.inventory.objects, cleaned.inventory.objects)
        with self.assertRaises(checkpoint.Refusal):
            self.review(final)

    def test_noop_partial_and_unapproved_removal_are_not_receipts(self):
        review = self.review()
        verified = self.verify(review, self.observation(at=NOW + timedelta(seconds=1)))
        with self.assertRaises(checkpoint.Refusal):
            self.reconcile(verified, self.observation(at=NOW + timedelta(seconds=2)))
        retired = self.manifests_retired()
        cleaned = self.versions_retired(retired)
        with self.assertRaises(checkpoint.Refusal):
            self.reconcile(verified, self.observation(cleaned, at=NOW + timedelta(seconds=2)))
        # A failed manifest reconciliation followed by an otherwise valid
        # fresh observation cannot advance to dependency or key retirement.
        for state in (retired, cleaned):
            with self.assertRaises(checkpoint.Refusal):
                self.review(self.observation(state, at=NOW + timedelta(seconds=3)))
        self.approve_baseline(self.observation(retired))
        review = self.review(self.observation(retired))
        verified = self.verify(review, self.observation(retired, at=NOW + timedelta(seconds=1)))
        partial = replace(retired, objects=tuple(obj for obj in retired.objects if obj.ref != self.fixture.old.ref))
        with self.assertRaises(checkpoint.Refusal):
            self.reconcile(verified, self.observation(partial, at=NOW + timedelta(seconds=2)))
        # Neither the previous baseline nor a failed phase grants advancement.
        for state in (partial, cleaned):
            with self.assertRaises(checkpoint.Refusal):
                self.review(self.observation(state, at=NOW + timedelta(seconds=2)))
        physical = self.observation(cleaned, at=NOW + timedelta(seconds=2)).backup.inventory
        physical = replace(physical, versions=physical.versions + physical_rows((self.fixture.old,)))
        with self.assertRaises(checkpoint.Refusal):
            self.reconcile(verified, self.observation(cleaned, at=NOW + timedelta(seconds=2), physical=physical))

    def test_stale_wrong_approval_scope_mixed_phase_and_delayed_observation_refuse(self):
        review = self.review()
        fresh = self.observation(at=NOW + timedelta(seconds=1))
        for invalid in (None, replace(self.approval(review), approved_review_digest=checkpoint.digest("different")),
                        self.approval(replace(review, object_refs=()))):
            with self.assertRaises(checkpoint.Refusal):
                self.verify(review, fresh, read_approval=lambda _: invalid)
        for altered in (replace(review, phase="retire-versions", object_refs=tuple(item.ref for item in review.plan.delete_versions)),
                        replace(review, key_refs=(self.fixture.orphan_key.ref,)),
                        replace(review, exclusion=replace(self.exclusion, identity="other"))):
            with self.assertRaises(checkpoint.Refusal):
                self.verify(altered, fresh, read_approval=lambda _: self.approval(altered))
        with self.assertRaises(checkpoint.Refusal):
            self.verify(review, self.observation())
        with self.assertRaises(checkpoint.Refusal):
            self.verify(review, fresh, verify_exclusion=lambda: None)
        order = []
        def approval(_):
            order.append("approval")
            return self.approval(review)
        def expired():
            order.append("observation")
            return self.observation(at=self.fixture.points[1].manifest.expires_at)
        with self.assertRaises(checkpoint.Refusal):
            self.verify(review, fresh, read_approval=approval, observe=expired)
        self.assertEqual(order, ["approval", "observation"])

    def test_unknown_and_shared_roots_and_post_observation_drift_refuse(self):
        hold = checkpoint.Hold("shared-external", SCOPE, "external", (), (self.fixture.orphan.ref,), (self.fixture.orphan_key.ref,))
        self.inventory = replace(self.inventory, holds=(hold,))
        review = self.review()
        self.assertNotIn(self.fixture.orphan.ref, {item.ref for item in review.plan.delete_versions})
        for changed in (replace(self.inventory, complete=False), replace(self.inventory, shared_roots_complete=False),
                        replace(self.inventory, holds=()), replace(self.inventory, holds=(replace(hold, kind="unknown"),)),
                        replace(self.inventory, holds=(replace(hold, objects=(replace(self.fixture.orphan.ref, version_id="unknown"),)),))):
            with self.assertRaises(checkpoint.Refusal):
                self.verify(review, self.observation(changed, at=NOW + timedelta(seconds=1)))
        fresh = self.observation(at=NOW + timedelta(seconds=1))
        verified = self.verify(review, fresh)
        after = self.manifests_retired()
        changed = replace(after, holds=())
        with self.assertRaises(checkpoint.Refusal):
            self.reconcile(verified, self.observation(changed, at=NOW + timedelta(seconds=2)))
        changed = replace(after, objects=tuple(replace(obj, active=True) if obj.ref == self.fixture.shared.ref else obj for obj in after.objects))
        with self.assertRaises(checkpoint.Refusal):
            self.reconcile(verified, self.observation(changed, at=NOW + timedelta(seconds=2)))
        unknown = VersionObservation(checkpoint.ObjectRef(BUCKET, "databases/unknown/wal", "unknown"), NOW, True, True, None)
        for physical in (replace(fresh.backup.inventory, versions=fresh.backup.inventory.versions + (unknown,)),
                         replace(fresh.backup.inventory, uploads=(MultipartUpload("databases/trove-archive/wal", "pending", NOW),))):
            with self.assertRaises(checkpoint.Refusal):
                self.verify(review, self.observation(at=NOW + timedelta(seconds=1), physical=physical))

    def test_reviewed_foreign_root_is_preserved_after_manifest_retirement(self):
        ref = checkpoint.ObjectRef(BUCKET, "databases/retained-other/wal/deleted", "foreign-marker")
        marker = VersionObservation(ref, NOW, True, True, None)
        root = publication.ExternalRoot(OTHER_SCOPE, (ref,), checkpoint.digest("independent external root"))
        before_backup = self.observation().backup.inventory
        physical = replace(before_backup, versions=before_backup.versions + (marker,))
        review = self.review(self.observation(physical=physical, external=(root,)))
        verified = self.verify(review, self.observation(at=NOW + timedelta(seconds=1), physical=physical, external=(root,)))
        retired = self.manifests_retired()
        physical = replace(physical, versions=tuple(row for row in physical.versions if row.ref != self.fixture.points[0].ref))
        after = self.observation(retired, at=NOW + timedelta(seconds=2), physical=physical, external=(root,))
        self.reconcile(verified, after)
        for changed in (replace(root, evidence_digest=checkpoint.digest("different root")), replace(root, refs=())):
            with self.assertRaises(checkpoint.Refusal):
                self.reconcile(verified, replace(after, backup=replace(after.backup, external_roots=(changed,))))

    def test_phase_cannot_leave_partially_retired_base_archive(self):
        inventory = self.manifests_retired()
        archive = inventory.archives[0]
        base = archive.bases[0]
        obj = next(obj for obj in inventory.objects if obj.ref == base.files[0])
        first = replace(obj, ref=replace(obj.ref, key=f"databases/{archive.server_name}/old-base/one", version_id="extra-one"))
        second = replace(obj, ref=replace(obj.ref, key=f"databases/{archive.server_name}/old-base/two", version_id="extra-two"))
        old_base = replace(base, base_id="extra", files=(first.ref, second.ref))
        archive = replace(archive, bases=archive.bases + (old_base,))
        hold = checkpoint.Hold("partial-base", SCOPE, "external", (), (second.ref,), ())
        inventory = replace(inventory, objects=inventory.objects + (first, second),
                            archives=(archive, *inventory.archives[1:]), holds=(hold,))
        plan = checkpoint.plan_pruning(inventory, POLICY)
        self.assertIn(first.ref, {item.ref for item in plan.delete_versions})
        self.assertNotIn(second.ref, {item.ref for item in plan.delete_versions})
        self.approve_baseline(self.observation(inventory))
        with self.assertRaises(checkpoint.Refusal):
            self.review(self.observation(inventory))

    def test_latest_exposure_and_markers_are_never_phase_candidates(self):
        self.inventory = self.manifests_retired()
        older = replace(self.fixture.orphan, ref=replace(self.fixture.orphan.ref, version_id="older"), latest=False)
        marker = replace(self.fixture.old, ref=replace(self.fixture.old.ref, version_id="marker"), kind="marker", logical_key=None, content=None)
        objects = tuple(replace(obj, latest=False) if obj.ref == self.fixture.old.ref else obj for obj in self.inventory.objects)
        self.inventory = replace(self.inventory, objects=objects + (older, marker))
        self.approve_baseline(self.observation())
        review = self.review()
        self.assertIn(older.ref, review.object_refs)
        self.assertIn(self.fixture.old.ref, review.object_refs)
        self.assertNotIn(self.fixture.orphan.ref, review.object_refs)
        self.assertNotIn(marker.ref, review.object_refs)
        for ref in (self.fixture.orphan.ref, marker.ref):
            bad = replace(review, object_refs=review.object_refs + (ref,))
            with self.assertRaises(checkpoint.Refusal):
                self.verify(bad, self.observation(at=NOW + timedelta(seconds=1)))

    def test_key_release_requires_residual_copy_readiness_and_preserves_version(self):
        self.inventory = self.versions_retired(self.manifests_retired())
        self.approve_baseline(self.observation())
        review = self.review()
        no_readiness = replace(self.inventory, keys=tuple(replace(item, retirement_ready=False) for item in self.inventory.keys))
        with self.assertRaises(checkpoint.Refusal):
            self.review(self.observation(no_readiness))
        with self.assertRaises(checkpoint.Refusal):
            self.verify(review, self.observation(no_readiness, at=NOW + timedelta(seconds=1)))
        verified = self.verify(review, self.observation(at=NOW + timedelta(seconds=1)))
        missing = replace(self.inventory, keys=tuple(item for item in self.inventory.keys if item.ref != self.fixture.orphan_key.ref))
        for changed in (self.inventory, missing, no_readiness):
            with self.assertRaises(checkpoint.Refusal):
                self.reconcile(verified, self.observation(changed, at=NOW + timedelta(seconds=2)))

    def test_later_phase_rechecks_independent_lineage_at_verification(self):
        retired = self.observation(self.manifests_retired())
        with self.assertRaises(checkpoint.Refusal):
            self.review(retired)
        anchor = pruning.review_baseline(retired, POLICY)
        for unapproved in (anchor, pruning.RecoveryBaseline(anchor, checkpoint.digest("wrong"))):
            self.lineage = unapproved
            with self.assertRaises(checkpoint.Refusal):
                self.review(retired)
        self.approve_baseline(retired)
        review = self.review(retired)
        approved = self.lineage
        fresh = self.observation(retired.inventory, at=NOW + timedelta(seconds=1))
        self.lineage = None
        with self.assertRaises(checkpoint.Refusal):
            self.verify(review, fresh)
        self.lineage = approved
        self.verify(review, fresh)
        # A later independently reviewed state requires its own phase review.
        self.approve_baseline(fresh)
        with self.assertRaises(checkpoint.Refusal):
            self.verify(review, self.observation(retired.inventory, at=NOW + timedelta(seconds=2)))

    def test_applied_mode_window_scope_and_observation_time_drift_refuse(self):
        observation = self.observation()
        review = self.review(observation)
        fresh = self.observation(at=NOW + timedelta(seconds=1))
        verified = self.verify(review, fresh)
        after = self.observation(self.manifests_retired(), at=NOW + timedelta(seconds=2))
        for change in (dict(mode="unbounded"), dict(window_days=POLICY.window_days + 1),
                       dict(window_days=True), dict(exclusion=replace(self.exclusion, identity="different")),
                       dict(observed_at=NOW - timedelta(seconds=1))):
            with self.subTest(change=change):
                with self.assertRaises(checkpoint.Refusal):
                    self.review(replace(observation, applied_policy=replace(observation.applied_policy, **change)))
                with self.assertRaises(checkpoint.Refusal):
                    self.verify(review, replace(fresh, applied_policy=replace(fresh.applied_policy, **change)))
                with self.assertRaises(checkpoint.Refusal):
                    self.reconcile(verified, replace(after, applied_policy=replace(after.applied_policy, **change)))
        with self.assertRaises(checkpoint.Refusal):
            self.verify(review, replace(fresh, applied_policy=None))

    def test_no_complete_fallback_refuses(self):
        with self.assertRaises(checkpoint.Refusal):
            self.review(self.observation(at=self.fixture.points[1].manifest.expires_at))


if __name__ == "__main__":
    unittest.main()
