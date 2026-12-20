//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import Grove


final class EnrollmentRepository: Module, Sendable {
    let database: any Database

    init(database: any Database) {
        self.database = database
    }

    func find(id: UUID) async throws -> Enrollment? {
        try await Enrollment.find(id, on: database)
    }

    func listByStudyId(_ studyId: UUID, on database: (any Database)? = nil) async throws -> [Enrollment] {
        try await Enrollment.query(on: database ?? self.database)
            .filter(\.$study.$id == studyId)
            .all()
    }

    func listByParticipantId(_ participantId: UUID, on transaction: (any Database)? = nil) async throws -> [Enrollment] {
        try await Enrollment.query(on: transaction ?? database)
            .filter(\.$participant.$id == participantId)
            .all()
    }

    func find(participantId: UUID, studyId: UUID) async throws -> Enrollment? {
        // swiftlint:disable:next first_where - Fluent query builder, not a Sequence
        try await Enrollment.query(on: database)
            .filter(\.$participant.$id == participantId)
            .filter(\.$study.$id == studyId)
            .first()
    }

    func create(
        _ enrollment: Enrollment, period: EnrollmentPeriod, on transaction: any Database, invitation: RecoveryInvitationCode? = nil
    ) async throws -> Enrollment {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        try period.validate()
        if let codeID = enrollment.$invitationCode.id {
            guard let invitation, let redemption = invitation.redemption, invitation.codeID == codeID,
                  invitation.studyID == enrollment.$study.id, redemption.participantID == enrollment.$participant.id,
                  redemption.enrollmentID == enrollment.id, redemption.revision == enrollment.currentRevision,
                  let code = try await InvitationCodeRepository.lock(id: codeID, study: invitation.studyID, on: transaction),
                  code.enrollment == nil, code.expiresAt.map({ $0 > Date() }) ?? true,
                  try await InvitationCodeRepository.retirement(codeID, on: transaction) == nil,
                  try await RecoveryInvitationCode.codeCreation(codeID, on: transaction) == invitation.createdAtMicroseconds else {
                throw ServerError.badRequest("Invalid or expired invitation code")
            }
        } else if invitation != nil {
            throw RecoveryGateError.mismatch
        }
        // Holds the lifecycle state until the enrollment commits, so a concurrent pause or closure waits for it.
        try await StudyLifecycle.current(studyID: enrollment.$study.id, on: transaction).requireRecruitment()
        try await enrollment.save(on: transaction)
        guard let stored = try await Enrollment.find(enrollment.requireID(), on: transaction), let start = stored.createdAt else {
            throw ServerError.unexpectedError
        }
        if let end = try period.resolve(at: start) {
            stored.endsAt = end
            try await stored.save(on: transaction)
        }
        guard let result = try await Enrollment.find(stored.requireID(), on: transaction) else { throw ServerError.unexpectedError }
        return result
    }

    func update(_ enrollment: Enrollment) async throws -> Enrollment {
        try await enrollment.update(on: database)
        return enrollment
    }
}
