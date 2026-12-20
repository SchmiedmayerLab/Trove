// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension RecoveryArtifactDiscard {
    private struct EnrollmentOwner: Equatable {
        let team: UUID
        let study: UUID
        let participant: UUID
        let enrollment: UUID
    }

    private struct EnrollmentPair: Hashable {
        let study: UUID
        let participant: UUID
    }

    private static let replayActor = AuditActor(issuer: "urn:trove:recovery", subject: "artifact-discard-replay")

    static func verifyResult(
        _ result: RecoveryJournalResult, operation: RecoveryRestriction, retired: inout Set<UUID>, audits: inout Set<UUID>
    ) throws {
        if case .artifactDiscarded(let effect) = result.outcome {
            guard let id = result.retiredArtifactID(in: operation), retired.insert(id).inserted, audits.insert(effect.auditID).inserted else {
                throw RecoveryJournalError.invalidRecord
            }
        }
    }

    /// Compare successful discards against all verified immutable redemptions before applying any effects.
    static func verifyEnrollmentLineage(in history: RecoveryJournal.History) throws {
        var byEnrollment = [UUID: EnrollmentOwner]()
        var byPair = [EnrollmentPair: EnrollmentOwner]()
        for entry in history.entries {
            guard case .invitationCodeRetired? = entry.result?.outcome,
                  case .invitationCode(let request) = entry.reservation.operation,
                  let redemption = request.redemption else { continue }
            let owner = EnrollmentOwner(
                team: request.teamID, study: request.studyID, participant: redemption.participantID, enrollment: redemption.enrollmentID
            )
            let pair = EnrollmentPair(study: owner.study, participant: owner.participant)
            guard byEnrollment.updateValue(owner, forKey: owner.enrollment) == nil,
                  byPair.updateValue(owner, forKey: pair) == nil else { throw RecoveryJournalError.invalidRecord }
        }
        for entry in history.entries {
            guard case .artifactDiscarded? = entry.result?.outcome,
                  case .artifactDiscard(let request) = entry.reservation.operation,
                  let participant = request.enrollmentParticipantID else { continue }
            guard case let .studyArtifact(team, study, _) = request.scope else { throw RecoveryJournalError.invalidRecord }
            let owner = EnrollmentOwner(team: team, study: study, participant: participant, enrollment: request.ownerID)
            let pair = EnrollmentPair(study: study, participant: participant)
            guard byEnrollment[owner.enrollment].map({ $0 == owner }) ?? true,
                  byPair[pair].map({ $0 == owner }) ?? true else { throw RecoveryGateError.mismatch }
        }
    }

    /// Only the exact, independently verified retirement receipt may suppress an earlier registry row.
    /// The receipt marker is inserted before this effect in the same globally fenced transaction.
    func replay(_ effect: RecoveryArtifactDiscardEffect, apply: Bool, on transaction: any Database) async throws {
        guard let sql = transaction as? any SQLDatabase else { throw RecoveryGateError.unsupportedDatabase }
        try await sql.raw("SET LOCAL row_security = off").run()
        try await requireUnreferenced(at: effect.timestamp, on: sql)
        try await verifyRetainedLineage(on: transaction)
        if let row = try await lockedArtifact(on: transaction) {
            try await verifyExistingOwner(on: sql)
            try await requireAttempt(on: sql)
            if apply {
                guard row.state == .staging || (row.state == .ready && effect.predecessor == .ready), row.lastDeletedAt == nil,
                      try await sql.raw("""
                        UPDATE public.stored_artifacts SET state = 'discarding', cleanup_after = \(effect.timestamp)
                        WHERE id = \(bind: artifactID) AND state IN ('staging', 'ready') RETURNING id
                        """)
                .all().count == 1 else { throw RecoveryGateError.mismatch }
            } else {
                guard row.state == .discarding else { throw RecoveryGateError.mismatch }
            }
        } else {
            // A pre-creation restore can omit this artifact altogether. Any dangling transfer is contradictory.
            guard try await sql.raw("""
                SELECT 1 WHERE EXISTS (SELECT FROM public.recording_transfer_attempts WHERE artifact_id = \(bind: artifactID))
                    OR EXISTS (SELECT FROM public.recording_transfer_receipts WHERE artifact_id = \(bind: artifactID))
                """)
                .all().isEmpty else { throw RecoveryGateError.mismatch }
        }
        if apply {
            guard try await sql.raw("""
                SELECT 1 FROM public.audit_events WHERE id = \(bind: effect.auditID) OR
                    (correlation_id = \(bind: effect.auditID) AND actor_issuer = \(bind: Self.replayActor.issuer))
                """)
                .all().isEmpty else { throw RecoveryGateError.mismatch }
            let scope = try artifactScope
            try await AuditRepository.recordMutation(.init(
                context: .init(actor: Self.replayActor, correlationID: effect.auditID),
                action: scope.discardAction,
                scope: scope.auditScope,
                target: .init(id: artifactID)
            ), on: transaction)
        }
        try await verifyAudit(effect, on: sql)
    }

    /// The old checkpoint may predate this incarnation, but any retained owner claim must agree.
    private func verifyRetainedLineage(on transaction: any Database) async throws {
        guard let sql = transaction as? any SQLDatabase else { throw RecoveryGateError.unsupportedDatabase }
        let owner: SQLQueryString
        switch scope {
        case let .studyArtifact(team, study, _):
            owner = "team_id = \(bind: team) AND study_id = \(bind: study) AND participant_id IS NULL AND source_id IS NULL"
            guard try await sql.raw("""
                SELECT 1 FROM public.recovery_study_identities WHERE study_id = \(bind: study) AND team_id IS DISTINCT FROM \(bind: team)
                """)
                .all().isEmpty else { throw RecoveryGateError.mismatch }
            if let participant = enrollmentParticipantID {
                guard try await sql.raw("""
                    SELECT 1 WHERE EXISTS (
                        SELECT FROM public.enrollments WHERE id = \(bind: ownerID)
                            AND (study_id, participant_id) IS DISTINCT FROM (\(bind: study), \(bind: participant))
                    ) OR EXISTS (
                        SELECT FROM public.recovery_scopes WHERE scope_kind = 2 AND scope_id = \(bind: ownerID)
                            AND (team_id, study_id, participant_id) IS DISTINCT FROM (\(bind: team), \(bind: study), \(bind: participant))
                    )
                    """)
                    .all().isEmpty else { throw RecoveryGateError.mismatch }
                try await verifyRedemptionLineage(team: team, study: study, participant: participant, on: transaction)
            }
        case let .sourceArtifact(participant, source, _):
            owner = "participant_id = \(bind: participant) AND source_id = \(bind: source) AND team_id IS NULL AND study_id IS NULL"
            guard try await sql.raw("""
                SELECT 1 WHERE EXISTS (
                    SELECT FROM public.source_bindings WHERE id = \(bind: source) AND participant_id IS DISTINCT FROM \(bind: participant)
                ) OR EXISTS (
                    SELECT FROM public.recovery_scopes WHERE scope_kind = 4 AND scope_id = \(bind: source)
                        AND participant_id IS DISTINCT FROM \(bind: participant)
                )
                """)
                .all().isEmpty else { throw RecoveryGateError.mismatch }
        default: throw RecoveryGateError.invalid
        }
        guard try await sql.raw("""
            SELECT 1 FROM public.recovery_scopes WHERE scope_kind = 6 AND scope_id = \(bind: artifactID) AND (\(owner)) IS NOT TRUE
            """)
            .all().isEmpty else { throw RecoveryGateError.mismatch }
    }

    /// An omitted enrollment can still have a permanent redemption identity. Both the enrollment ID and
    /// the participant/study pair are unique native claims and must agree with the artifact's owner.
    private func verifyRedemptionLineage(team: UUID, study: UUID, participant: UUID, on transaction: any Database) async throws {
        guard let sql = transaction as? any SQLDatabase else { throw RecoveryGateError.unsupportedDatabase }
        let rows = try await sql.raw("""
            SELECT id, study_id, enrollment_id, participant_id, request, effect FROM public.invitation_code_retirements
            WHERE enrollment_id = \(bind: ownerID) OR (study_id = \(bind: study) AND participant_id = \(bind: participant))
            """)
            .all()
        guard rows.count <= 1 else { throw RecoveryGateError.mismatch }
        guard let row = rows.first else {
            return
        }
        let code = try row.decode(column: "id", as: UUID.self)
        guard try row.decode(column: "study_id", as: UUID.self) == study,
              try row.decode(column: "enrollment_id", as: UUID?.self) == ownerID,
              try row.decode(column: "participant_id", as: UUID?.self) == participant,
              let retirement = try await InvitationCodeRepository.retirement(code, on: transaction),
              retirement.request.teamID == team, retirement.request.studyID == study,
              retirement.request.redemption?.enrollmentID == ownerID, retirement.request.redemption?.participantID == participant,
              try RecoveryJournalEncoding.encode(retirement.request) == row.decode(column: "request", as: Data.self),
              try RecoveryJournalEncoding.encode(retirement.effect) == row.decode(column: "effect", as: Data.self) else {
            throw RecoveryGateError.mismatch
        }
    }

    private func verifyExistingOwner(on sql: any SQLDatabase) async throws {
        switch scope {
        case let .studyArtifact(team, study, _):
            guard try await sql.raw("SELECT 1 FROM public.studies WHERE id = \(bind: study) AND group_id = \(bind: team)")
                .all().count == 1 else { throw RecoveryGateError.mismatch }
        case let .sourceArtifact(participant, source, _):
            guard try await sql.raw("""
                SELECT 1 FROM public.source_bindings WHERE id = \(bind: source) AND participant_id = \(bind: participant)
                """)
                .all().count == 1 else { throw RecoveryGateError.mismatch }
        default: throw RecoveryGateError.invalid
        }
    }

    func verifyAudit(_ effect: RecoveryArtifactDiscardEffect, on sql: any SQLDatabase) async throws {
        let owner: SQLQueryString
        switch scope {
        case let .studyArtifact(team, study, _):
            owner = "group_id = \(bind: team) AND study_id = \(bind: study) AND participant_id IS NULL AND source_binding_id IS NULL"
        case let .sourceArtifact(participant, source, _):
            owner = "participant_id = \(bind: participant) AND source_binding_id = \(bind: source) AND group_id IS NULL AND study_id IS NULL"
        default: throw RecoveryGateError.invalid
        }
        guard try await sql.raw("""
            SELECT id FROM public.audit_events WHERE target_id = \(bind: artifactID)
                AND action = \(bind: artifactScope.discardAction.rawValue) AND outcome = 'succeeded' AND \(owner)
                AND (id = \(bind: effect.auditID) OR (correlation_id = \(bind: effect.auditID)
                    AND actor_issuer = \(bind: Self.replayActor.issuer) AND actor_subject = \(bind: Self.replayActor.subject)))
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
    }
}
