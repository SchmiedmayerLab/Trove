// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension RecoveryMembershipReplay {
    private func verifyDelegationOwner(
        _ request: RecoveryDelegationRevocation, grant: DelegationGrant?, on transaction: any Database, sql: any SQLDatabase
    ) async throws -> AuditActor? {
        guard let member = try await TeamMembershipRepository.lock(request.membershipID, in: request.teamID, on: transaction) else {
            // A grant and its issuing membership may both be post-cut. A surviving conflicting identity is never an omission.
            guard grant == nil, try await sql.raw("SELECT id FROM public.team_memberships WHERE id = \(bind: request.membershipID)").all().isEmpty else {
                throw RecoveryGateError.mismatch
            }
            return nil
        }
        let created = timestamp(request.createdAtMicroseconds)
        guard try await principal(member.member, transaction) == request.principalID,
              try await sql.raw("""
                  SELECT id FROM public.team_memberships WHERE id = \(bind: request.membershipID) AND group_id = \(bind: request.teamID)
                    AND created_at <= \(created) AND (removed_at IS NULL OR removed_at > \(created))
                  """)
                  .all().count == 1 else { throw RecoveryGateError.mismatch }
        if let grant {
            guard grant.grantor == member.member,
                  try await RecoveryDelegationRevocation.capture(grant, principalID: request.principalID, on: transaction) == request else {
                throw RecoveryGateError.mismatch
            }
        }
        return member.member
    }

    private func verifyOmittedDelegationCreation(
        _ request: RecoveryDelegationRevocation, owner: AuditActor?, on transaction: any Database, sql: any SQLDatabase
    ) async throws {
        let rows = try await sql.raw("""
            SELECT study_id, group_id, actor_issuer, actor_subject, outcome FROM public.audit_events
            WHERE action = 'delegation.created' AND target_id = \(bind: request.delegationID) LIMIT 2
            """)
            .all()
        guard rows.count <= 1 else { throw RecoveryGateError.mismatch }
        guard let row = rows.first else {
            return
        }
        guard try row.decode(column: "study_id", as: UUID?.self) == request.studyID,
              try row.decode(column: "group_id", as: UUID?.self) == request.teamID,
              try row.decode(column: "outcome", as: String.self) == "succeeded" else { throw RecoveryGateError.mismatch }
        let actor = try AuditActor(
            issuer: row.decode(column: "actor_issuer", as: String.self), subject: row.decode(column: "actor_subject", as: String.self)
        )
        if let owner {
            guard actor == owner else { throw RecoveryGateError.mismatch }
        } else {
            guard try await principal(actor, transaction) == request.principalID else { throw RecoveryGateError.mismatch }
        }
    }

    private func verifyCheckpointDelegationAudit(
        _ request: RecoveryDelegationRevocation, event: AuditEvent, on sql: any SQLDatabase
    ) async throws {
        let auditID = event.context.correlationID
        let actor = event.context.actor
        // The checkpoint may contain the original committed audit or an earlier recovery audit linked to it.
        // A surviving original audit ID must agree even when a recovery audit also exists.
        let rows = try await sql.raw("""
            SELECT (action = 'delegation.revoked' AND scope_kind = 'study' AND target_id = \(bind: request.delegationID)
                AND study_id IS NOT DISTINCT FROM \(bind: request.studyID) AND group_id IS NOT DISTINCT FROM \(bind: request.teamID)
                AND outcome = 'succeeded' AND target_version IS NOT DISTINCT FROM \(bind: event.target.version)
                AND (id = \(bind: auditID) OR (actor_issuer = \(bind: actor.issuer) AND actor_subject = \(bind: actor.subject)
                    AND correlation_id = \(bind: auditID)))) AS matches
            FROM public.audit_events WHERE id = \(bind: auditID)
                OR (action = 'delegation.revoked' AND target_id = \(bind: request.delegationID)) LIMIT 2
            """)
            .all()
        guard rows.count == 1, let row = rows.first, try row.decode(column: "matches", as: Bool.self) else { throw RecoveryGateError.mismatch }
    }

    private func delegationTarget(
        _ request: RecoveryDelegationRevocation, on transaction: any Database, sql: any SQLDatabase
    ) async throws -> DelegationGrant? {
        let grant = try await DelegationRepository.find(id: request.delegationID, studyID: request.studyID, on: transaction)
        if grant == nil {
            guard try await sql.raw("SELECT id FROM public.study_delegations WHERE id = \(bind: request.delegationID)").all().isEmpty else {
                throw RecoveryGateError.mismatch
            }
        }
        let owner = try await verifyDelegationOwner(request, grant: grant, on: transaction, sql: sql)
        if grant == nil {
            try await verifyOmittedDelegationCreation(request, owner: owner, on: transaction, sql: sql)
        }
        return grant
    }

    /// A missing post-checkpoint delegation is represented by its immutable revocation audit and the exact sealed receipt.
    /// Never recreate its client authority or substitute a different membership.
    func replayDelegation(
        _ request: RecoveryDelegationRevocation,
        _ effect: RecoveryDelegationEffect,
        apply: Bool,
        on transaction: any Database,
        checkpoint: Bool = false
    ) async throws {
        guard let sql = transaction as? any SQLDatabase, try await TeamRows.lock(request.teamID, on: transaction) != nil else {
            throw RecoveryGateError.missingTarget
        }
        try await RecoveryStudyGrantRestriction.lockStudy(request.studyID, team: request.teamID, on: transaction)
        let grant = try await delegationTarget(request, on: transaction, sql: sql)
        if apply {
            guard try await !DelegationRepository.hasRevocation(id: request.delegationID, on: transaction) else { throw RecoveryGateError.mismatch }
            if let grant {
                guard grant.revokedAt == nil, try await sql.raw("""
                    UPDATE public.study_delegations SET revoked_at = \(timestamp(effect.effectiveAtMicroseconds))
                    WHERE id = \(bind: request.delegationID) AND study_id = \(bind: request.studyID) AND group_id = \(bind: request.teamID)
                        AND grantor_membership_id = \(bind: request.membershipID) AND revoked_at IS NULL RETURNING id
                    """)
                    .all().count == 1 else { throw RecoveryGateError.mismatch }
            }
        }
        if grant != nil {
            guard try await DelegationRepository.times(request.delegationID, on: transaction).revoked == effect.effectiveAtMicroseconds else {
                throw RecoveryGateError.mismatch
            }
        }
        let actor = AuditActor(issuer: "urn:trove:recovery", subject: "delegation-replay")
        let event = request.event(context: .init(actor: actor, correlationID: effect.auditID), effect: effect)
        if checkpoint {
            try await verifyCheckpointDelegationAudit(request, event: event, on: sql)
        } else {
            try await audit(event, apply: apply, on: sql)
        }
    }
}
