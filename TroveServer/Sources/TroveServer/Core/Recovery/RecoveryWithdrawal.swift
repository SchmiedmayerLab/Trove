// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension RecoveryWithdrawal {
    /// Called under the restriction claim or the global restore fence. Never trust the preflight owner alone.
    static func lock(
        participantID: UUID, enrollmentID: UUID, actor: AuditActor?, on transaction: any Database
    ) async throws -> (Enrollment, AuditActor) {
        let repository = ConsentRepository(database: transaction)
        let participant = try await repository.lockParticipant(id: participantID, on: transaction)
        let identity = AuditActor(issuer: participant.identityProviderIssuer, subject: participant.identityProviderId)
        let enrollment = try await repository.lockForWithdrawal(id: enrollmentID, on: transaction)
        guard enrollment.$participant.id == participantID, actor == nil || actor == identity else {
            throw RecoveryGateError.mismatch
        }
        return (enrollment, identity)
    }

    static func capture(
        _ enrollment: Enrollment, principalID: UUID, at time: Date, on transaction: any Database
    ) async throws -> Self {
        guard let study = try await Study.find(enrollment.$study.id, on: transaction), enrollment.createdAt != nil else {
            throw RecoveryGateError.missingTarget
        }
        let timeline = try await ConsentCollectionTimeline.load(enrollment: enrollment, on: transaction, asOf: time)
        _ = try await ConsentService.collectionWindows(timeline, studyID: enrollment.$study.id, on: transaction)
        let history = try timeline.enumerated().map { index, window in
            let acceptance = window.acceptance
            guard acceptance.stateVersion == Int64(index + 2) else { throw RecoveryGateError.mismatch }
            return Adoption(
                consentID: acceptance.consentID,
                publicationID: acceptance.publicationID,
                revision: acceptance.revision,
                acceptedAt: try GroupService.microseconds(acceptance.acceptedAt)
            )
        }
        let (created, _) = try await RecoveryInvitationCode.enrollmentTimes(enrollment.requireID(), on: transaction)
        return try Self(
            teamID: study.$group.id,
            studyID: enrollment.$study.id,
            participantID: enrollment.$participant.id,
            principalID: principalID,
            enrollmentID: enrollment.requireID(),
            createdAtMicroseconds: created,
            predecessorVersion: enrollment.stateVersion,
            revision: enrollment.currentRevision,
            adoptions: history
        )
    }

    /// Read the database timestamp directly. Date conversion can lose a microsecond on a round trip.
    static func effectiveTime(_ id: UUID, on transaction: any Database) async throws -> Int64 {
        guard let sql = transaction as? any SQLDatabase, let time = try await sql.raw("""
            SELECT (extract(epoch FROM withdrawn_at) * 1000000)::bigint AS micros
            FROM public.enrollments WHERE id = \(bind: id) AND withdrawn_at IS NOT NULL
            """)
            .first(decodingColumn: "micros", as: Int64.self) else { throw RecoveryGateError.mismatch }
        return time
    }

    static func inactive(on sql: any SQLDatabase) async throws -> Bool {
        switch sql.dialect.name {
        case "sqlite": return true
        case "postgresql":
            return try await sql.raw("SELECT public.trove_recovery_inactive() AS inactive")
                .first(decodingColumn: "inactive", as: Bool.self) == true
        default: throw RecoveryGateError.unsupportedDatabase
        }
    }

    /// Registration holds the same enrollment write lock through pending insertion. After an ordinary
    /// owner lock, a fresh statement observes any earlier reservation. Never wait for a gate under that lock.
    static func requireAvailable(_ ids: [UUID], on sql: any SQLDatabase) async throws {
        guard !ids.isEmpty, try await !inactive(on: sql) else {
            return
        }
        guard try await sql.raw("""
            SELECT singleton FROM public.recovery_environment WHERE active
                AND current_setting('transaction_isolation') = 'read committed' FOR SHARE NOWAIT
            """)
            .all().count == 1 else { throw RecoveryGateError.inactive }
        guard try await sql.raw("""
            SELECT 1 FROM public.enrollments e JOIN public.studies s ON s.id = e.study_id
            JOIN public.recovery_pending p ON p.writing AND (
                (p.scope_kind = 0 AND p.scope_id = s.group_id) OR (p.scope_kind = 1 AND p.scope_id = s.id)
                OR (p.scope_kind = 2 AND (p.scope_id = e.id OR EXISTS (
                    SELECT FROM public.recovery_scopes r WHERE r.scope_kind = 2 AND r.scope_id = p.scope_id
                        AND r.study_id = e.study_id AND r.participant_id = e.participant_id
                ))))
            WHERE e.id IN (\(binds: ids)) LIMIT 1
            """)
            .all().isEmpty else { throw RecoveryGateError.pending }
    }

    func verifyOwner(_ actual: Self) throws {
        guard teamID == actual.teamID, studyID == actual.studyID, participantID == actual.participantID,
              enrollmentID == actual.enrollmentID, principalID == actual.principalID,
              createdAtMicroseconds == actual.createdAtMicroseconds else { throw RecoveryGateError.mismatch }
    }
}
