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


final class ParticipantEnrollmentService: Module, @unchecked Sendable {
    @Dependency(EnrollmentRepository.self) var enrollmentRepository
    @Dependency(TaskAssignmentSettings.self) var taskAssignment
    @Dependency(ProfileService.self) var profileService
    @Dependency(StudyRepository.self) var studyRepository
    @Dependency(PublishedStudyRepository.self) var publishedStudyRepository
    @Dependency(InvitationCodeService.self) var invitationCodeService
    @Dependency(AuthorizationService.self) var authorizationService
    @Dependency(ConsentRepository.self) var consentRepository

    private static func requireEligibility(_ participant: Participant, for published: PublishedStudy) throws {
        let environment = StudyDefinition.ParticipationCriterion.EvaluationEnvironment(
            age: participant.age(at: Date()),
            region: Locale.Region(participant.region),
            language: Locale.Language(identifier: participant.language),
            enabledCustomKeys: []
        )
        guard published.metadata.participationCriterion.evaluate(environment) else {
            throw ServerError.forbidden("Participant does not satisfy this study's participation criteria")
        }
    }

    func enroll(studyId: UUID, invitationCode: String?) async throws -> Enrollment {
        let context = try AuthContext.checkIsParticipant().auditContext
        let participantId = try await profileService.getProfile().requireId()
        do {
            return try await enrollmentRepository.database.transaction { transaction in
                try await TeamRows.useReadCommitted(on: transaction)
                let participant = try await self.lockParticipant(participantId, actor: context.actor, on: transaction)
                // The study lock keeps the latest published revision unchanged until the enrollment commits.
                let study = try await self.studyRepository.studyForDisclosure(id: studyId, on: transaction)
                guard let published = try await self.publishedStudyRepository.findLatestPublished(forStudyId: studyId, on: transaction) else {
                    throw ServerError.notFound(resource: "PublishedStudy", identifier: studyId.uuidString)
                }
                try Self.requireEligibility(participant, for: published)
                _ = try published.collectionPolicy.validatedRequirements(studyID: studyId, revision: published.revision)
                var code: InvitationCode?
                if published.enrollmentCondition == .requiresInvitationCode {
                    guard let invitationCode else { throw ServerError.badRequest("This study requires an invitation code") }
                    code = try await self.invitationCodeService.lockAvailable(invitationCode, studyId: studyId, on: transaction)
                }
                let enrollment = try await self.enrollmentRepository.create(
                    .init(participantId: participantId, studyId: studyId, currentRevision: published.revision, invitationCodeId: code?.id),
                    period: published.collectionPolicy.enrollmentPeriod,
                    on: transaction
                )
                if let code {
                    try await self.invitationCodeService.redeem(code, for: enrollment, study: study, context: context, on: transaction)
                }
                return enrollment
            }
        } catch where (error as? any DatabaseError)?.isConstraintFailure == true {
            throw ServerError.conflict("Already enrolled in this study or invitation code has already been used")
        }
    }

    private func lockParticipant(_ id: UUID, actor: AuditActor, on transaction: any Database) async throws -> Participant {
        let participant = try await consentRepository.lockParticipant(id: id, on: transaction)
        guard participant.identityProviderIssuer == actor.issuer, participant.identityProviderId == actor.subject else {
            throw ServerError.forbidden
        }
        return participant
    }

    func listParticipantEnrollments() async throws -> [Enrollment] {
        let participant = try await profileService.getProfile()
        return try await enrollmentRepository.listByParticipantId(try participant.requireId())
    }

    func withdraw(enrollmentId: UUID) async throws -> Enrollment {
        let owner = try await authorizationService.checkParticipantHasEnrollmentAccess(id: enrollmentId)
        let participantID = owner.$participant.id
        let context = try AuthContext.checkIsParticipant().auditContext
        return try await enrollmentRepository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            // Serialize withdrawal with disclosure in participant, then enrollment lock order.
            _ = try await self.lockParticipant(participantID, actor: context.actor, on: transaction)
            let enrollment = try await self.consentRepository.lockEnrollment(id: enrollmentId, on: transaction)
            guard enrollment.$participant.id == participantID else { throw ServerError.forbidden }
            guard enrollment.withdrawnAt == nil else {
                throw ServerError.conflict("Already withdrawn from this study")
            }
            guard let study = try await Study.find(enrollment.$study.id, on: transaction) else {
                throw ServerError.notFound("Study not found")
            }
            let scope = AuditEvent.Scope.study(studyID: enrollment.$study.id, groupID: study.$group.id)
            enrollment.stateVersion = try await self.consentRepository.advanceEnrollmentVersion(
                id: enrollmentId, expectedVersion: enrollment.stateVersion, on: transaction
            )
            // The withdrawal and the invalidation of its open tasks carry one time.
            let now = Date()
            enrollment.withdrawnAt = now
            try await enrollment.save(on: transaction)
            try await AuditRepository.recordMutation(AuditEvent(
                context: context,
                action: .enrollmentWithdrawn,
                scope: scope,
                target: .init(id: enrollmentId, version: String(enrollment.stateVersion))
            ), on: transaction)
            let tasks = try TaskOccurrenceStore(
                on: transaction, enrollment: enrollment, context: context, scope: scope, horizonDays: self.taskAssignment.horizonDays
            )
            _ = try await tasks.reconcile(now: now)
            return enrollment
        }
    }
}
