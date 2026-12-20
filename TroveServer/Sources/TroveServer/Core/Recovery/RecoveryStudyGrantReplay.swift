// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


/// Only a prior, verified post-cut PI replacement can account for an absent grant.
struct RecoveryOmittedPI: Sendable {
    let teamID: UUID
    let studyID: UUID
    let membershipID: UUID
    let principalID: UUID
    let grantedAtMicroseconds: Int64

    static func absent(_ id: UUID, on sql: any SQLDatabase) async throws -> Bool {
        try await sql.raw("SELECT id FROM public.study_grants WHERE id = \(bind: id)").all().isEmpty
    }

    func matches(_ request: RecoveryStudyGrantRestriction) -> Bool {
        request.teamID == teamID && request.studyID == studyID && request.membershipID == membershipID
            && request.principalID == principalID && request.kind == .principalInvestigator
            && request.grantedAtMicroseconds == grantedAtMicroseconds
    }

    func matches(_ grant: RecoveryMembershipEffect.GrantRevocation, member: RecoveryMembershipOperation) -> Bool {
        member.teamID == teamID && grant.studyID == studyID && member.membershipID == membershipID
            && member.principalID == principalID && grant.kind == .principalInvestigator
            && grant.effectiveAtMicroseconds >= grantedAtMicroseconds
    }
}


extension RecoveryMembershipReplay {
    private func replayExistingStudyGrant(
        _ target: SQLQueryString, actor: AuditActor, effective: SQLQueryString, apply: Bool, on sql: any SQLDatabase
    ) async throws {
        if apply {
            guard try await sql.raw("""
                UPDATE public.study_grants SET revoked_at = \(effective),
                    revoked_by_issuer = \(bind: actor.issuer), revoked_by_subject = \(bind: actor.subject)
                WHERE \(target) AND revoked_at IS NULL RETURNING id
                """)
                .all().count == 1 else { throw RecoveryGateError.mismatch }
        }
        guard try await sql.raw("""
            SELECT id FROM public.study_grants WHERE \(target) AND revoked_at = \(effective)
                AND revoked_by_issuer = \(bind: actor.issuer) AND revoked_by_subject = \(bind: actor.subject)
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
    }

    /// The post-cut replacement and its original grant audit must both be absent from the restore.
    func omittedSuccessor(
        _ request: RecoveryStudyGrantRestriction, effect: RecoveryStudyGrantEffect, on transaction: any Database
    ) async throws -> RecoveryOmittedPI? {
        guard let replacement = effect.replacement, let membership = request.replacementMembershipID else {
            return nil
        }
        guard let sql = transaction as? any SQLDatabase else { throw RecoveryGateError.unsupportedDatabase }
        guard try await RecoveryOmittedPI.absent(replacement.grantID, on: sql),
              try await sql.raw("""
                  SELECT id FROM public.audit_events WHERE id = \(bind: replacement.auditID)
                      OR (target_id = \(bind: replacement.grantID) AND action = 'study.access.granted')
                  """)
                  .all().isEmpty else { throw RecoveryGateError.mismatch }
        return .init(
            teamID: request.teamID,
            studyID: request.studyID,
            membershipID: membership,
            principalID: replacement.principalID,
            grantedAtMicroseconds: replacement.grantedAtMicroseconds
        )
    }

    /// Restrict only the recorded grant. A PI replacement is a live grant receipt and confers no authority during restore.
    func replayStudyGrant(
        _ request: RecoveryStudyGrantRestriction,
        _ effect: RecoveryStudyGrantEffect,
        apply: Bool,
        omitted: RecoveryOmittedPI?,
        on transaction: any Database
    ) async throws {
        guard let sql = transaction as? any SQLDatabase, try await TeamRows.lock(request.teamID, on: transaction) != nil else {
            throw RecoveryGateError.missingTarget
        }
        try await RecoveryStudyGrantRestriction.lockStudy(request.studyID, team: request.teamID, on: transaction)
        guard let member = try await TeamMembershipRepository.lock(request.membershipID, in: request.teamID, on: transaction),
              try await principal(member.member, transaction) == request.principalID else {
            throw RecoveryGateError.missingTarget
        }
        let actor = AuditActor(issuer: "urn:trove:recovery", subject: "study-grant-replay")
        let effective = timestamp(effect.effectiveAtMicroseconds)
        let target: SQLQueryString = """
            id = \(bind: request.grantID) AND group_id = \(bind: request.teamID) AND study_id = \(bind: request.studyID)
                AND membership_id = \(bind: request.membershipID) AND kind = \(bind: request.kind.rawValue)
                AND granted_at = \(timestamp(request.grantedAtMicroseconds))
            """
        guard !apply || member.removedAt == nil else { throw RecoveryGateError.mismatch }
        if try await RecoveryOmittedPI.absent(request.grantID, on: sql) {
            guard omitted?.matches(request) == true else { throw RecoveryGateError.missingTarget }
        } else {
            guard omitted == nil else { throw RecoveryGateError.mismatch }
            try await replayExistingStudyGrant(target, actor: actor, effective: effective, apply: apply, on: sql)
        }
        let event = AuditEvent(
            context: .init(actor: actor, correlationID: effect.auditID),
            action: .studyAccessRevoked,
            scope: .study(studyID: request.studyID, groupID: request.teamID),
            target: .init(id: request.grantID, version: request.kind.rawValue)
        )
        try await audit(event, apply: apply, on: sql)
    }
}
