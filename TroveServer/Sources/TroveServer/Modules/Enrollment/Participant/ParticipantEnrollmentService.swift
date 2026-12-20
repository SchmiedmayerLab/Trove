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
import GroveStudyDefinition
import SQLKit


final class ParticipantEnrollmentService: Module, @unchecked Sendable {
    @Dependency(EnrollmentRepository.self) var enrollmentRepository
    @Dependency(TaskAssignmentSettings.self) var taskAssignment
    @Dependency(ProfileService.self) var profileService
    @Dependency(PublishedStudyRepository.self) var publishedStudyRepository
    @Dependency(InvitationCodeService.self) var invitationCodeService
    @Dependency(AuthorizationService.self) var authorizationService
    @Dependency(ConsentRepository.self) var consentRepository

    let recovery: RecoveryMembershipMode

    init(recovery: RecoveryMembershipMode = .inactive) {
        self.recovery = recovery
    }

    func enroll(studyId: UUID, invitationCode: String?) async throws -> Enrollment {
        let participant = try await profileService.getProfile()
        let participantId = try participant.requireId()

        guard let publishedStudy = try await publishedStudyRepository.findLatestPublished(forStudyId: studyId) else {
            throw ServerError.notFound(resource: "PublishedStudy", identifier: studyId.uuidString)
        }

        let environment = StudyDefinition.ParticipationCriterion.EvaluationEnvironment(
            age: participant.age(at: Date()),
            region: Locale.Region(participant.region),
            language: Locale.Language(identifier: participant.language),
            enabledCustomKeys: []
        )
        guard publishedStudy.metadata.participationCriterion.evaluate(environment) else {
            throw ServerError.forbidden("Participant does not satisfy this study's participation criteria")
        }

        var invitationCodeId: UUID?
        if publishedStudy.enrollmentCondition == .requiresInvitationCode {
            guard let code = invitationCode else {
                throw ServerError.badRequest("This study requires an invitation code")
            }
            invitationCodeId = try await invitationCodeService.validateCode(code, studyId: studyId)
        }

        let enrollment = Enrollment(
            participantId: participantId,
            studyId: studyId,
            currentRevision: publishedStudy.revision,
            invitationCodeId: invitationCodeId
        )

        _ = try publishedStudy.collectionPolicy.validatedRequirements(studyID: studyId, revision: publishedStudy.revision)

        do {
            return try await enrollmentRepository.create(enrollment, period: publishedStudy.collectionPolicy.enrollmentPeriod)
        } catch where (error as? any DatabaseError)?.isConstraintFailure == true {
            throw ServerError.conflict("Already enrolled in this study or invitation code has already been used")
        }
    }

    func listParticipantEnrollments() async throws -> [Enrollment] {
        let participant = try await profileService.getProfile()
        return try await enrollmentRepository.listByParticipantId(try participant.requireId())
    }

    func withdraw(enrollmentId: UUID) async throws -> Enrollment {
        let owner = try await authorizationService.checkParticipantHasEnrollmentAccess(id: enrollmentId)
        let context = try AuthContext.checkIsParticipant().auditContext
        if case .active(let runtime) = recovery {
            return try await journalWithdrawal(owner, context: context, runtime: runtime)
        }
        return try await enrollmentRepository.database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase, try await RecoveryWithdrawal.inactive(on: sql) else {
                throw RecoveryGateError.inactive
            }
            let (enrollment, _) = try await RecoveryWithdrawal.lock(
                participantID: owner.$participant.id, enrollmentID: enrollmentId, actor: context.actor, on: transaction
            )
            guard enrollment.$study.id == owner.$study.id else { throw ServerError.forbidden }
            _ = try await self.applyWithdrawal(enrollment, context: context, on: transaction)
            return enrollment
        }
    }

    func applyWithdrawal(_ enrollment: Enrollment, context: AuditEvent.Context, on transaction: any Database) async throws -> AuditReceipt {
        guard enrollment.withdrawnAt == nil else {
            throw ServerError.conflict("Already withdrawn from this study")
        }
        guard let study = try await Study.find(enrollment.$study.id, on: transaction) else {
            throw ServerError.notFound("Study not found")
        }
        let id = try enrollment.requireID()
        let scope = AuditEvent.Scope.study(studyID: enrollment.$study.id, groupID: study.$group.id)
        enrollment.stateVersion = try await consentRepository.advanceEnrollmentVersion(
            id: id, expectedVersion: enrollment.stateVersion, on: transaction
        )
        let now = Date()
        enrollment.withdrawnAt = now
        try await enrollment.save(on: transaction)
        let receipt = try await AuditRepository.recordMutation(AuditEvent(
            context: context,
            action: .enrollmentWithdrawn,
            scope: scope,
            target: .init(id: id, version: String(enrollment.stateVersion))
        ), on: transaction)
        let tasks = try TaskOccurrenceStore(
            on: transaction, enrollment: enrollment, context: context, scope: scope, horizonDays: taskAssignment.horizonDays
        )
        _ = try await tasks.reconcile(now: now)
        return receipt
    }
}
