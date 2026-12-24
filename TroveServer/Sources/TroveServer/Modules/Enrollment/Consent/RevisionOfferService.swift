// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import GroveStudyDefinition
import TroveAPIServer


extension ConsentService {
    /// The participation criteria and the retained invitation evidence a forward revision requires.
    static func eligibility(
        for published: PublishedStudy, enrollment: Enrollment, participant: Participant, on database: any Database
    ) async throws -> Components.Schemas.RevisionOffer.EligibilityPayload {
        let environment = StudyDefinition.ParticipationCriterion.EvaluationEnvironment(
            age: participant.age(at: Date()),
            region: Locale.Region(participant.region),
            language: LocaleCodes.spokenLanguage(of: participant.language),
            enabledCustomKeys: []
        )
        guard published.metadata.participationCriterion.evaluate(environment) else {
            return .participationCriteriaNotMet
        }
        if published.enrollmentCondition == .requiresInvitationCode {
            guard let invitationID = enrollment.$invitationCode.id,
                  let invitation = try await InvitationCode.find(invitationID, on: database),
                  invitation.$study.id == enrollment.$study.id else {
                return .invitationRequired
            }
        }
        return .eligible
    }

    /// Reads the offer without changing the enrollment, its assignments or its collection plan.
    func revisionOffer(enrollmentID: UUID) async throws -> Components.Schemas.RevisionOffer {
        let owned = try await authorizationService.checkParticipantHasEnrollmentAccess(id: enrollmentID)
        return try await repository.database.transaction { transaction in
            // The state tag belongs to the enrollment read here; a consent sent with a stale tag fails with 412.
            guard let enrollment = try await Enrollment.find(enrollmentID, on: transaction),
                enrollment.$participant.id == owned.$participant.id
            else {
                throw ServerError.notFound("Enrollment not found")
            }
            let offer = try await self.adoptedRevision(for: enrollment, id: enrollmentID, on: transaction)
            let active = enrollment.withdrawnAt == nil && (enrollment.endsAt.map { Date() < $0 } ?? true)
            let lifecycle = try await StudyLifecycle.current(studyID: enrollment.$study.id, on: transaction, lock: nil)
            guard active, lifecycle.collectsData else {
                return offer
            }
            guard let participant = try await Participant.find(enrollment.$participant.id, on: transaction) else {
                throw ServerError.notFound("Participant not found")
            }
            return try await self.forwardOffer(offer, enrollment: enrollment, participant: participant, on: transaction)
        }
    }

    private func forwardOffer(
        _ current: Components.Schemas.RevisionOffer, enrollment: Enrollment, participant: Participant, on transaction: any Database
    ) async throws -> Components.Schemas.RevisionOffer {
        var offer = current
        let batchSize = 32
        var beforeRevision: Int?
        while true {
            let query = PublishedStudy.query(on: transaction)
                .field(\.$revision)
                .field(\.$metadata)
                .field(\.$enrollmentCondition)
                .field(\.$bundleDigest)
                .field(\.$createdAt)
                .field(\.$definitionSchemaVersion)
                .field(\.$executionCapability)
                .filter(\.$study.$id == enrollment.$study.id)
                .filter(\.$revision > enrollment.currentRevision)
                .sort(\.$revision, .descending)
                .limit(batchSize)
            if let beforeRevision {
                query.filter(\.$revision < beforeRevision)
            }
            let candidates = try await query.all()
            for candidate in candidates {
                let eligibility = try await Self.eligibility(for: candidate, enrollment: enrollment, participant: participant, on: transaction)
                if eligibility == .eligible {
                    offer.offeredRevision = candidate.revision
                    offer.offeredBundleSha256 = candidate.bundleDigest
                    offer.publishedAt = candidate.createdAt
                    offer.reconsentRequired = true
                    offer.eligibility = eligibility
                    offer.capabilities = .init(
                        definitionSchemaVersion: candidate.definitionSchemaVersion,
                        executionCapability: candidate.executionCapability
                    )
                    return offer
                }
                // Preserve the newest reason if no forward revision qualifies.
                offer.eligibility = offer.eligibility ?? eligibility
            }
            guard candidates.count == batchSize, let last = candidates.last else {
                return offer
            }
            beforeRevision = last.revision
        }
    }

    private func adoptedRevision(
        for enrollment: Enrollment, id enrollmentID: UUID, on transaction: any Database
    ) async throws -> Components.Schemas.RevisionOffer {
        guard let current = try await publishedStudyRepository.find(
            studyId: enrollment.$study.id, revision: enrollment.currentRevision, on: transaction
        ) else {
            throw ServerError.internalServerError("Adopted study publication is unavailable")
        }
        return .init(
            enrollmentId: enrollmentID.uuidString.lowercased(),
            currentRevision: enrollment.currentRevision,
            currentBundleSha256: current.bundleDigest,
            enrollmentStateVersion: enrollment.stateVersion,
            enrollmentETag: EnrollmentStateTag.make(enrollmentID: enrollmentID, version: enrollment.stateVersion),
            reconsentRequired: false
        )
    }
}


extension Controller {
    func getParticipantRevisionOffer(
        _ input: Operations.GetParticipantRevisionOffer.Input
    ) async throws -> Operations.GetParticipantRevisionOffer.Output {
        let offer = try await consentService.revisionOffer(enrollmentID: input.path.enrollmentId.requireId())
        return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(offer)))
    }
}
