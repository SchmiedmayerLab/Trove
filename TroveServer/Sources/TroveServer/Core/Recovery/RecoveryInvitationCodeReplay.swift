// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


/// A verified earlier redemption whose enrollment was omitted by the checkpoint. It confers no enrollment access.
struct RecoveryOmittedEnrollment: Sendable {
    let request: RecoveryInvitationCode
    let effect: RecoveryInvitationCodeEffect

    func verify(_ withdrawal: RecoveryWithdrawal) throws {
        guard let redemption = request.redemption, withdrawal.validHistory,
              withdrawal.teamID == request.teamID, withdrawal.studyID == request.studyID,
              withdrawal.participantID == redemption.participantID, withdrawal.principalID == request.principalID,
              withdrawal.enrollmentID == redemption.enrollmentID, withdrawal.createdAtMicroseconds == effect.effectiveAtMicroseconds else {
            throw RecoveryGateError.mismatch
        }
        if let first = withdrawal.adoptions.first {
            guard first.revision >= redemption.revision,
                  withdrawal.adoptions.allSatisfy({ adoption in
                      (adoption.revision == redemption.revision) == (adoption.publicationID == redemption.publicationID)
                          && (effect.endsAtMicroseconds.map { adoption.acceptedAt < $0 } ?? true)
                  }) else { throw RecoveryGateError.mismatch }
        } else {
            guard withdrawal.predecessorVersion == 1, withdrawal.revision == redemption.revision else { throw RecoveryGateError.mismatch }
        }
    }
}


extension RecoveryInvitationCode {
    private static func micros(_ column: String, on sql: any SQLDatabase) -> SQLQueryString {
        if sql.dialect.name == "sqlite" {
            return "CAST(round(\(ident: column) * 1000000) AS BIGINT)"
        }
        return "(extract(epoch FROM \(ident: column)) * 1000000)::bigint"
    }

    static func codeCreation(_ code: UUID, on transaction: any Database) async throws -> Int64 {
        guard let sql = transaction as? any SQLDatabase,
              let time = try await sql.raw("""
                  SELECT \(micros("created_at", on: sql)) AS micros FROM invitation_codes WHERE id = \(bind: code)
                  """)
                  .first(decodingColumn: "micros", as: Int64.self) else { throw RecoveryGateError.missingTarget }
        return time
    }

    static func enrollmentTimes(_ id: UUID, on transaction: any Database) async throws -> (Int64, Int64?) {
        guard let sql = transaction as? any SQLDatabase,
              let row = try await sql.raw("""
                  SELECT \(micros("created_at", on: sql)) AS start, \(micros("ends_at", on: sql)) AS finish FROM enrollments WHERE id = \(bind: id)
                  """)
                  .first() else { throw RecoveryGateError.missingTarget }
        return (try row.decode(column: "start", as: Int64.self), try row.decode(column: "finish", as: Int64?.self))
    }

    static func verifyLiveAudit(
        _ request: Self, effect: RecoveryInvitationCodeEffect, actor: AuditActor, on transaction: any Database
    ) async throws {
        guard let sql = transaction as? any SQLDatabase,
              try await sql.raw("""
                  SELECT id FROM audit_events WHERE id = \(bind: effect.auditID) AND action = \(bind: request.action.rawValue)
                    AND actor_issuer = \(bind: RedactedSQLBind(value: actor.issuer)) AND actor_subject = \(bind: RedactedSQLBind(value: actor.subject))
                    AND group_id = \(bind: request.teamID) AND study_id = \(bind: request.studyID) AND target_id = \(bind: request.codeID)
                    AND target_version = \(bind: request.auditVersion) AND outcome = 'succeeded'
                  """)
                  .all().count == 1 else { throw RecoveryGateError.mismatch }
    }

    func verifyEnrollment(_ enrollment: Enrollment, effect: RecoveryInvitationCodeEffect, on transaction: any Database) async throws {
        guard let redemption, enrollment.id == redemption.enrollmentID, enrollment.$participant.id == redemption.participantID,
              enrollment.$study.id == studyID, enrollment.$invitationCode.id == codeID, enrollment.currentRevision >= redemption.revision,
              let publication = try await PublishedStudy.find(redemption.publicationID, on: transaction),
              publication.$study.id == studyID, publication.revision == redemption.revision,
              publication.enrollmentCondition == .requiresInvitationCode else { throw RecoveryGateError.mismatch }
        let (start, end) = try await Self.enrollmentTimes(redemption.enrollmentID, on: transaction)
        guard start == effect.effectiveAtMicroseconds, end == effect.endsAtMicroseconds else { throw RecoveryGateError.mismatch }
    }
}


extension RecoveryMembershipReplay {
    private func verifyRedemption(
        _ request: RecoveryInvitationCode, effect: RecoveryInvitationCodeEffect, on transaction: any Database
    ) async throws -> Bool {
        // swiftlint:disable:next first_where - Fluent query builder
        let linked = try await Enrollment.query(on: transaction).filter(\.$invitationCode.$id == request.codeID).first()
        guard let redemption = request.redemption else {
            guard linked == nil else { throw RecoveryGateError.mismatch }
            return false
        }
        if let participant = try await Participant.find(redemption.participantID, on: transaction) {
            let actor = AuditActor(issuer: participant.identityProviderIssuer, subject: participant.identityProviderId)
            guard try await principal(actor, transaction) == request.principalID else { throw RecoveryGateError.mismatch }
        }
        // A publication absent at the checkpoint is not recreated. Any surviving evidence must agree with the admission.
        if let publication = try await PublishedStudy.find(redemption.publicationID, on: transaction) {
            guard publication.$study.id == request.studyID, publication.revision == redemption.revision,
                  publication.enrollmentCondition == .requiresInvitationCode else { throw RecoveryGateError.mismatch }
        }
        let sameRevision = try await PublishedStudy.query(on: transaction)
            .filter(\.$study.$id == request.studyID)
            .filter(\.$revision == redemption.revision)
            .all()
        guard sameRevision.allSatisfy({ $0.id == redemption.publicationID }) else { throw RecoveryGateError.mismatch }
        if let enrollment = try await Enrollment.find(redemption.enrollmentID, on: transaction) {
            guard linked?.id == enrollment.id else { throw RecoveryGateError.mismatch }
            try await request.verifyEnrollment(enrollment, effect: effect, on: transaction)
            return false
        } else {
            let count = try await Enrollment.query(on: transaction)
                .filter(\.$participant.$id == redemption.participantID)
                .filter(\.$study.$id == request.studyID)
                .count()
            guard linked == nil, count == 0 else { throw RecoveryGateError.mismatch }
            return true
        }
    }

    func replayInvitationCode(
        _ request: RecoveryInvitationCode, _ effect: RecoveryInvitationCodeEffect, apply: Bool, on transaction: any Database
    ) async throws -> RecoveryOmittedEnrollment? {
        guard let sql = transaction as? any SQLDatabase, try await TeamRows.lock(request.teamID, on: transaction) != nil else {
            throw RecoveryGateError.missingTarget
        }
        try await RecoveryStudyGrantRestriction.lockStudy(request.studyID, team: request.teamID, on: transaction)
        if let present = try await InvitationCode.find(request.codeID, on: transaction) {
            guard present.$study.id == request.studyID,
                  try await InvitationCodeRepository.lock(id: request.codeID, study: request.studyID, on: transaction) != nil,
                  try await RecoveryInvitationCode.codeCreation(request.codeID, on: transaction) == request.createdAtMicroseconds else {
                throw RecoveryGateError.mismatch
            }
        }
        let omitted = try await verifyRedemption(request, effect: effect, on: transaction)
        let stored = try await InvitationCodeRepository.retirement(request.codeID, on: transaction)
        if apply {
            guard stored == nil else { throw RecoveryGateError.mismatch }
            try await InvitationCodeRepository.retire(request, effect: effect, on: transaction)
        } else {
            guard stored == .init(request: request, effect: effect) else { throw RecoveryGateError.mismatch }
        }
        let actor = AuditActor(issuer: "urn:trove:recovery", subject: "invitation-code-replay")
        try await audit(request.event(context: .init(actor: actor, correlationID: effect.auditID)), apply: apply, on: sql)
        return omitted ? .init(request: request, effect: effect) : nil
    }
}
