# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Review one retention phase and reconcile independently observed results.

Observers, approval records and exclusion must come from trusted authorities.
This module neither executes retirement nor issues an approval or a fence.
"""

from dataclasses import dataclass, replace
from datetime import datetime
from typing import Literal

import recovery_checkpoint as checkpoint
from recovery_checkpoint_publication import BackupObservation, Exclusion, _backup, _reconcile_physical


_require = checkpoint._require


@dataclass(frozen=True)
class AppliedPolicy:
    """Independently observed applied recovery policy under the scoped exclusion."""

    exclusion: Exclusion
    observed_at: datetime
    mode: str
    window_days: int


@dataclass(frozen=True)
class PruningObservation:
    inventory: checkpoint.Inventory
    backup: BackupObservation
    applied_policy: AppliedPolicy


@dataclass(frozen=True)
class PhaseReview:
    exclusion: Exclusion
    plan: checkpoint.PruningPlan
    phase: Literal["retire-manifests", "retire-versions", "release-key-pins"]
    object_refs: tuple[checkpoint.ObjectRef, ...]
    key_refs: tuple[checkpoint.KeyRef, ...]
    backup_digest: str
    external_roots_digest: str
    lineage_digest: str | None


@dataclass(frozen=True)
class PhaseApproval:
    """Exact owner-reviewed record returned by an independent approval reader."""

    review: PhaseReview
    approved_review_digest: str


@dataclass(frozen=True)
class VerifiedPhase:
    review: PhaseReview
    approval: PhaseApproval
    before: PruningObservation


@dataclass(frozen=True)
class ObservationAnchor:
    exclusion: Exclusion
    observed_at: datetime
    state_digest: str


@dataclass(frozen=True)
class RecoveryBaseline:
    """An exact observation anchor independently reviewed and approved for recovery."""

    anchor: ObservationAnchor
    approved_anchor_digest: str


@dataclass(frozen=True)
class PhaseReceipt:
    anchor: ObservationAnchor
    phase: str
    review_digest: str
    before_digest: str
    after_digest: str


def _policy(observation, policy):
    checkpoint._record(observation, PruningObservation)
    checkpoint._record(observation.backup, BackupObservation)
    checkpoint._record(observation.inventory, checkpoint.Inventory)
    applied = observation.applied_policy
    checkpoint._record(applied, AppliedPolicy)
    checkpoint._record(applied.exclusion, Exclusion)
    checkpoint._time(applied.observed_at)
    _require(applied.exclusion == observation.backup.exclusion
             and applied.observed_at == observation.inventory.observed_at,
             "Applied policy observation does not bind the reviewed scope and time")
    observed_policy = checkpoint.RetentionPolicy.from_recovery_policy({
        "mode": applied.mode, "window_days": applied.window_days})
    checkpoint._record(policy, checkpoint.RetentionPolicy)
    _require(observed_policy == policy, "Applied recovery policy differs from reviewed policy")


def _anchor(observation, at):
    # Compare independently observed state across observation times. The
    # anchor time remains bound, while transient storage clock evidence is
    # immaterial to pruning eligibility.
    state = replace(observation, inventory=replace(observation.inventory, observed_at=at),
                    backup=replace(observation.backup, observed_at=at, storage_time_lower_bound=None),
                    applied_policy=replace(observation.applied_policy, observed_at=at))
    return ObservationAnchor(observation.backup.exclusion, at, checkpoint.digest(state))


def review_baseline(observation: PruningObservation, policy: checkpoint.RetentionPolicy) -> ObservationAnchor:
    """Prepare the exact state for separate independent recovery-baseline review."""
    _policy(observation, policy)
    checkpoint.plan_pruning(observation.inventory, policy)
    _physical(observation, observation.backup.exclusion)
    return _anchor(observation, observation.inventory.observed_at)


def _lineage(phase, observation, read_lineage):
    if phase == "retire-manifests":
        return None
    _require(read_lineage is not None, "Later pruning phases require independently verified reconciliation or baseline")
    # The trusted reader must return the latest verified reconciliation or
    # separately approved recovery baseline for this exclusion. A proposed
    # anchor, unverified receipt, or attempted action is not authority.
    record = read_lineage(observation.backup.exclusion)
    if type(record) is PhaseReceipt:
        _require(record.phase in ("retire-manifests", "retire-versions")
                 or (record.phase == "release-key-pins" and phase == "release-key-pins"),
                 "Prior reconciliation does not establish the required phase lineage")
        for value in (record.review_digest, record.before_digest, record.after_digest):
            checkpoint._digest(value)
    else:
        checkpoint._record(record, RecoveryBaseline)
        _require(record.approved_anchor_digest == checkpoint.digest(record.anchor), "Recovery baseline is not independently approved")
    anchor = record.anchor
    checkpoint._record(anchor, ObservationAnchor)
    checkpoint._time(anchor.observed_at)
    checkpoint._digest(anchor.state_digest)
    _require(anchor.observed_at <= observation.inventory.observed_at
             and anchor == _anchor(observation, anchor.observed_at),
             "Pruning state differs from the reconciled or independently reviewed baseline")
    return checkpoint.digest(record)


def _physical(observation: PruningObservation, exclusion: Exclusion):
    checkpoint._record(observation, PruningObservation)
    checkpoint._record(observation.backup, BackupObservation)
    checkpoint._scope(observation.inventory.scope, exclusion.scope)
    _require(observation.inventory.observed_at == observation.backup.observed_at,
             "Physical and scoped pruning observations differ in time")
    backup, rows, _ = _backup(observation.backup, exclusion)
    # Logical inventory must already have passed plan_pruning or verify_plan.
    objects = {obj.ref: obj for obj in observation.inventory.objects}
    archives = {archive.server_name: archive for archive in observation.inventory.archives}
    _reconcile_physical(observation.backup, observation.inventory, objects, archives, backup, rows)
    return backup


def _phase(plan: checkpoint.PruningPlan):
    if plan.retire_manifests:
        return "retire-manifests", tuple(item.ref for item in plan.retire_manifests), ()
    if plan.delete_versions:
        return "retire-versions", tuple(item.ref for item in plan.delete_versions), ()
    if plan.key_pin_candidates:
        return "release-key-pins", (), tuple(item.ref for item in plan.key_pin_candidates)
    raise checkpoint.Refusal("No eligible retention phase")


def _remaining_archive(archive, removed):
    bases = []
    for base in archive.bases:
        files = set(base.files)
        if files.intersection(removed):
            _require(files <= removed, "Phase would leave an incomplete base archive")
        else:
            bases.append(base)
    return replace(archive, bases=tuple(bases),
                   histories=tuple(item for item in archive.histories if item.ref not in removed),
                   wal=tuple(item for item in archive.wal if item.ref not in removed))


def _expected_inventory(before: checkpoint.Inventory, review: PhaseReview) -> checkpoint.Inventory:
    """Expected metadata delta for comparison only; never an observation."""
    removed = set(review.object_refs)
    pins = set(review.key_refs)
    return replace(before,
                   objects=tuple(item for item in before.objects if item.ref not in removed),
                   checkpoints=tuple(item for item in before.checkpoints if item.ref not in removed),
                   archives=tuple(_remaining_archive(item, removed) for item in before.archives),
                   keys=tuple(replace(item, pinned=False) if item.ref in pins else item for item in before.keys))


def review_phase(observation: PruningObservation, policy: checkpoint.RetentionPolicy, *, read_lineage=None) -> PhaseReview:
    """Prepare an exact single-phase review from complete independent observations."""
    checkpoint._record(observation, PruningObservation)
    checkpoint._record(observation.backup, BackupObservation)
    checkpoint._record(observation.backup.exclusion, Exclusion)
    _policy(observation, policy)
    plan = checkpoint.plan_pruning(observation.inventory, policy)
    exclusion = observation.backup.exclusion
    backup = _physical(observation, exclusion)
    phase, objects, keys = _phase(plan)
    review = PhaseReview(exclusion, plan, phase, objects, keys, checkpoint.digest(backup),
                         checkpoint.digest(observation.backup.external_roots), _lineage(phase, observation, read_lineage))
    # Reject an operation that cannot leave a valid catalog and a complete
    # fallback even if all its exact references were retired successfully.
    checkpoint.plan_pruning(_expected_inventory(observation.inventory, review), policy)
    return review


def _approved(review, approval):
    checkpoint._record(review, PhaseReview)
    checkpoint._record(review.plan, checkpoint.PruningPlan)
    checkpoint._record(review.exclusion, Exclusion)
    checkpoint._record(approval, PhaseApproval)
    checkpoint._record(approval.review, PhaseReview)
    _require(approval.review == review and approval.approved_review_digest == checkpoint.digest(review),
             "Exact pruning phase has no verified owner approval")
    _require((review.phase, review.object_refs, review.key_refs) == _phase(review.plan),
             "Pruning review combines, skips or alters phases")


def _held(review, verify_exclusion):
    held = verify_exclusion()
    checkpoint._record(held, Exclusion)
    _require(held == review.exclusion, "Reviewed pruning exclusion is not held")


def _verify_fresh(review, observation, policy, read_lineage):
    _policy(observation, policy)
    checkpoint.verify_plan(review.plan, observation.inventory, policy)
    backup = _physical(observation, review.exclusion)
    _require(checkpoint.digest(backup) == review.backup_digest
             and checkpoint.digest(observation.backup.external_roots) == review.external_roots_digest,
             "Physical backup inventory or reviewed external roots changed")
    _require(_lineage(review.phase, observation, read_lineage) == review.lineage_digest, "Reviewed pruning phase lineage changed")
    checkpoint.plan_pruning(_expected_inventory(observation.inventory, review), policy)


def verify_phase(review: PhaseReview, policy: checkpoint.RetentionPolicy, *, observe, read_approval,
                 verify_exclusion, read_lineage=None) -> VerifiedPhase:
    """Read approval, then re-observe and validate the reviewed phase under exclusion."""
    try:
        checkpoint._record(review, PhaseReview)
        _held(review, verify_exclusion)
        approval = read_approval(checkpoint.digest(review))
        _approved(review, approval)
        _held(review, verify_exclusion)
        fresh = observe()
        _verify_fresh(review, fresh, policy, read_lineage)
        _held(review, verify_exclusion)
        return VerifiedPhase(review, approval, fresh)
    except Exception:
        raise checkpoint.Refusal("Could not establish the exact approved pruning phase") from None


def reconcile_phase(verified: VerifiedPhase, policy: checkpoint.RetentionPolicy, *, observe,
                    verify_exclusion, read_lineage=None) -> PhaseReceipt:
    """Require the exact post-action state; a partial or attempted action proves nothing."""
    try:
        checkpoint._record(verified, VerifiedPhase)
        review = verified.review
        _approved(review, verified.approval)
        _held(review, verify_exclusion)
        _verify_fresh(review, verified.before, policy, read_lineage)
        after = observe()
        _policy(after, policy)
        expected = _expected_inventory(verified.before.inventory, review)
        # Reuse exact plan verification to check all retained refs, roots,
        # key metadata, journal, catalog and eligibility at the new time.
        checkpoint.verify_plan(checkpoint.plan_pruning(expected, policy), after.inventory, policy)
        backup = _physical(after, review.exclusion)
        removed = set(review.object_refs)
        before_backup = verified.before.backup.inventory
        expected_backup = replace(before_backup, versions=tuple(row for row in before_backup.versions if row.ref not in removed))
        _require(checkpoint.digest(backup) == checkpoint.digest(expected_backup)
                 and checkpoint.digest(after.backup.external_roots) == review.external_roots_digest,
                 "Pruning phase did not leave the exact reviewed physical and external roots")
        _held(review, verify_exclusion)
        return PhaseReceipt(_anchor(after, after.inventory.observed_at), review.phase, checkpoint.digest(review),
                            checkpoint.digest(verified.before), checkpoint.digest(after))
    except Exception:
        raise checkpoint.Refusal("Pruning result is incomplete or changed; independently reobserve and review a new plan") from None
