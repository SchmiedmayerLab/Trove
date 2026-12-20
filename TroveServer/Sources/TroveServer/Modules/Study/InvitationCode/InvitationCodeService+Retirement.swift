// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension InvitationCodeService {
    struct CodeCommand: Sendable {
        let study: Study
        let codeID: UUID
        let context: AuditEvent.Context
        let redemption: RecoveryInvitationCode.Redemption?
        let presentedCode: String?

        func matches(_ request: RecoveryInvitationCode) throws -> Bool {
            guard request.studyID == (try study.requireID()), request.teamID == study.$group.id, request.codeID == codeID else {
                return false
            }
            return request.redemption?.participantID == redemption?.participantID
                && request.redemption?.publicationID == redemption?.publicationID && request.redemption?.revision == redemption?.revision
        }
    }

    enum CodePreparation: Sendable {
        case retired(Enrollment?)
        case retire(RecoveryInvitationCode)
    }

    func authorize(_ command: CodeCommand, on transaction: any Database) async throws {
        if let redemption = command.redemption {
            let participant = try await consentRepository.lockParticipant(id: redemption.participantID, on: transaction)
            guard participant.identityProviderIssuer == command.context.actor.issuer,
                  participant.identityProviderId == command.context.actor.subject else { throw ServerError.forbidden }
            _ = try await Self.lockStudy(command.study, on: transaction)
        } else {
            try await Self.authorizeEditor(command.study, actor: command.context.actor, on: transaction)
        }
    }

    func lockCode(_ command: CodeCommand, on transaction: any Database) async throws -> InvitationCode {
        guard let code = try await InvitationCodeRepository.lock(id: command.codeID, study: command.study.requireID(), on: transaction),
              try await matchesPresentedCode(command, code: code, on: transaction) else {
            if command.redemption != nil { throw ServerError.badRequest("Invalid or expired invitation code") }
            throw ServerError.notFound(resource: "InvitationCode", identifier: command.codeID.uuidString)
        }
        return code
    }

    private func matchesPresentedCode(_ command: CodeCommand, code: InvitationCode, on transaction: any Database) async throws -> Bool {
        guard let presented = command.presentedCode else {
            return command.redemption == nil
        }
        guard command.redemption != nil, code.credentialVerifier == InvitationCode.verifier(presented) else {
            return false
        }
        if code.code != InvitationCode.retiredMarker(command.codeID) {
            return presented == code.code
        }
        // A redeemed code can only identify its exact existing retirement receipt for an authenticated retry.
        guard let retired = try await InvitationCodeRepository.retirement(command.codeID, on: transaction),
              retired.request.redemption != nil else { return false }
        return try command.matches(retired.request)
    }

    func publication(
        _ redemption: RecoveryInvitationCode.Redemption, study: UUID, on transaction: any Database
    ) async throws -> PublishedStudy {
        guard let publication = try await PublishedStudy.query(on: transaction)
            .filter(\.$study.$id == study)
            .sort(\.$revision, .descending)
            .first(), publication.id == redemption.publicationID,
              publication.revision == redemption.revision, publication.enrollmentCondition == .requiresInvitationCode,
              let participant = try await Participant.find(redemption.participantID, on: transaction) else {
            throw ServerError.conflict("Study admission changed")
        }
        try ParticipantEnrollmentService.requireEligibility(participant, for: publication)
        _ = try publication.collectionPolicy.validatedRequirements(studyID: study, revision: redemption.revision)
        try await StudyLifecycle.current(studyID: study, on: transaction).requireRecruitment()
        return publication
    }

    func prepareCode(
        _ command: CodeCommand, principal: UUID?, enrollmentID: UUID?, on transaction: any Database
    ) async throws -> CodePreparation {
        let code = try await lockCode(command, on: transaction)
        if let retired = try await InvitationCodeRepository.retirement(command.codeID, on: transaction) {
            guard try command.matches(retired.request), retired.request.principalID == principal else {
                throw command.redemption == nil ? ServerError.conflict("The invitation code has been retired")
                    : ServerError.badRequest("Invalid or expired invitation code")
            }
            return .retired(try await response(command, request: retired.request, effect: retired.effect, on: transaction))
        }
        guard code.enrollment == nil else {
            throw command.redemption == nil ? ServerError.conflict("Cannot delete an invitation code that has already been redeemed")
                : ServerError.badRequest("Invalid or expired invitation code")
        }
        var redemption: RecoveryInvitationCode.Redemption?
        if let intent = command.redemption {
            let study = try command.study.requireID()
            guard code.expiresAt.map({ $0 > Date() }) ?? true else { throw ServerError.badRequest("Invalid or expired invitation code") }
            _ = try await publication(intent, study: study, on: transaction)
            let existing = try await Enrollment.query(on: transaction)
                .filter(\.$study.$id == study)
                .filter(\.$participant.$id == intent.participantID)
                .count()
            let retired = try await InvitationCodeRepository.hasRetiredEnrollment(
                participant: intent.participantID, study: study, principal: principal, on: transaction
            )
            guard existing == 0, !retired else {
                throw ServerError.conflict("Already enrolled in this study")
            }
            redemption = .init(
                participantID: intent.participantID,
                enrollmentID: enrollmentID ?? intent.enrollmentID,
                publicationID: intent.publicationID,
                revision: intent.revision
            )
        }
        let created = try await RecoveryInvitationCode.codeCreation(command.codeID, on: transaction)
        return .retire(try .init(
            teamID: command.study.$group.id,
            studyID: command.study.requireID(),
            codeID: command.codeID,
            createdAtMicroseconds: created,
            principalID: principal,
            redemption: redemption
        ))
    }

    func applyCode(
        _ request: RecoveryInvitationCode, context: AuditEvent.Context, on transaction: any Database
    ) async throws -> (RecoveryInvitationCodeEffect, Enrollment?) {
        let enrollment: Enrollment?
        let effective: Int64
        let end: Int64?
        if let redemption = request.redemption {
            let publication = try await publication(redemption, study: request.studyID, on: transaction)
            let stored = try await enrollmentRepository.create(
                .init(
                    participantId: redemption.participantID,
                    studyId: request.studyID,
                    currentRevision: redemption.revision,
                    invitationCodeId: request.codeID,
                    id: redemption.enrollmentID
                ),
                period: publication.collectionPolicy.enrollmentPeriod,
                on: transaction,
                invitation: request
            )
            enrollment = stored
            (effective, end) = try await RecoveryInvitationCode.enrollmentTimes(redemption.enrollmentID, on: transaction)
        } else {
            enrollment = nil
            guard let sql = transaction as? any SQLDatabase else { throw RecoveryGateError.unsupportedDatabase }
            effective = max(request.createdAtMicroseconds, try GroupService.microseconds(await TeamRows.currentTime(on: sql)))
            end = nil
        }
        let audit = try await AuditRepository.recordMutation(request.event(context: context), on: transaction)
        let effect = RecoveryInvitationCodeEffect(effectiveAtMicroseconds: effective, auditID: audit.id, endsAtMicroseconds: end)
        try await InvitationCodeRepository.retire(request, effect: effect, on: transaction)
        return (effect, enrollment)
    }

    func response(
        _ command: CodeCommand, request: RecoveryInvitationCode, effect: RecoveryInvitationCodeEffect, on transaction: any Database
    ) async throws -> Enrollment? {
        guard try await InvitationCodeRepository.retirement(request.codeID, on: transaction) == .init(request: request, effect: effect),
              try await RecoveryInvitationCode.codeCreation(request.codeID, on: transaction) == request.createdAtMicroseconds else {
            throw RecoveryGateError.mismatch
        }
        try await RecoveryInvitationCode.verifyLiveAudit(request, effect: effect, actor: command.context.actor, on: transaction)
        guard let redemption = request.redemption else {
            return nil
        }
        guard let enrollment = try await Enrollment.find(redemption.enrollmentID, on: transaction), enrollment.stateVersion == 1,
              enrollment.withdrawnAt == nil else { throw ServerError.conflict("The enrollment changed") }
        try await request.verifyEnrollment(enrollment, effect: effect, on: transaction)
        return enrollment
    }
}
