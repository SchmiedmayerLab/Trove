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

    static func requireEligibility(_ participant: Participant, for published: PublishedStudy) throws {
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
        let participant = try await profileService.getProfile()
        let participantId = try participant.requireId()

        guard let publishedStudy = try await publishedStudyRepository.findLatestPublished(forStudyId: studyId) else {
            throw ServerError.notFound(resource: "PublishedStudy", identifier: studyId.uuidString)
        }

        let study = try await invitationCodeService.study(studyId)

        do {
            if publishedStudy.enrollmentCondition == .requiresInvitationCode {
                guard let code = invitationCode else { throw ServerError.badRequest("This study requires an invitation code") }
                return try await invitationCodeService.redeem(
                    code, study: study, participantID: participantId, published: publishedStudy, context: context
                )
            }
            return try await invitationCodeService.studyEffect(study, writing: false) { transaction in
                let locked = try await self.consentRepository.lockParticipant(id: participantId, on: transaction)
                guard locked.identityProviderIssuer == context.actor.issuer, locked.identityProviderId == context.actor.subject else {
                    throw ServerError.forbidden
                }
                _ = try await InvitationCodeService.lockStudy(study, on: transaction)
                try await self.requireNoRetiredAdmission(participantID: participantId, study: studyId, actor: context.actor, on: transaction)
                guard let latest = try await PublishedStudy.query(on: transaction)
                    .filter(\.$study.$id == studyId)
                    .sort(\.$revision, .descending)
                    .first(), latest.id == publishedStudy.id else {
                    throw ServerError.conflict("Study admission changed")
                }
                try Self.requireEligibility(locked, for: latest)
                _ = try latest.collectionPolicy.validatedRequirements(studyID: studyId, revision: latest.revision)
                return try await self.enrollmentRepository.create(
                    .init(participantId: participantId, studyId: studyId, currentRevision: publishedStudy.revision),
                    period: publishedStudy.collectionPolicy.enrollmentPeriod,
                    on: transaction
                )
            }
        } catch where (error as? any DatabaseError)?.isConstraintFailure == true {
            throw ServerError.conflict("Already enrolled in this study or invitation code has already been used")
        }
    }

    private func requireNoRetiredAdmission(participantID: UUID, study: UUID, actor: AuditActor, on transaction: any Database) async throws {
        var principal: UUID?
        if case .active(let runtime) = recovery, try await InvitationCodeRepository.hasRetiredPrincipal(study: study, on: transaction) {
            principal = try await runtime.principal(actor, transaction)
        }
        let retired = try await InvitationCodeRepository.hasRetiredEnrollment(
            participant: participantID, study: study, principal: principal, on: transaction
        )
        guard !retired else {
            throw ServerError.conflict("Already enrolled in this study")
        }
    }

    func listParticipantEnrollments() async throws -> [Enrollment] {
        let participant = try await profileService.getProfile()
        let id = try participant.requireID()
        let enrollments = try await enrollmentRepository.listByParticipantId(id)
        guard case .active(let runtime) = recovery, !enrollments.isEmpty else {
            return enrollments
        }
        var scopes = Set<RecoveryScopeID>()
        for enrollment in enrollments {
            guard let study = try await Study.find(enrollment.$study.id, on: enrollmentRepository.database) else {
                throw GroupService.recoveryUnavailable
            }
            scopes.insert(try .study(team: study.$group.id, study: study.requireID()))
        }
        let listed = try Dictionary(uniqueKeysWithValues: enrollments.map { (try $0.requireID(), $0.$study.id) })
        do {
            return try await runtime.gates.effect(RecoveryGateScopes(read: scopes)) { transaction in
                let current = try await self.enrollmentRepository.listByParticipantId(id, on: transaction)
                guard try Dictionary(uniqueKeysWithValues: current.map { (try $0.requireID(), $0.$study.id) }) == listed else {
                    throw RecoveryGateError.mismatch
                }
                return current
            }
        } catch is RecoveryGateError {
            throw GroupService.recoveryUnavailable
        }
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
