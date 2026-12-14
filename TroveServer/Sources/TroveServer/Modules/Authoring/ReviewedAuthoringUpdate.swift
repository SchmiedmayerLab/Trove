// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import TroveAPIServer


struct ReviewedAuthoringUpdate: Sendable {
    let jobID: UUID
    let sha256: String
    let componentID: UUID
    let instrument: Components.Schemas.QuestionnaireComponentInput

    static func requireFresh(until deadline: Date) throws {
        guard deadline > Date() else { throw ServerError.conflict("Candidate evidence expired") }
    }

    func requireJob(
        study: Study, context: AuditEvent.Context, validatorIdentity: String?, on database: any Database
    ) async throws -> (record: AuthoringJobRecord, deadline: Date) {
        let job = try await StudyService.job(id: jobID, study: study.requireId(), owner: StudyService.authoringOwner(context), on: database)
        try study.requireDraftRevision(job.baseRevision)
        try job.requireOpen()
        guard job.reviewSHA256 == sha256 else {
            throw ServerError.conflict("Authoring review changed. Select the current review before applying.")
        }
        _ = try job.verifiedSource()
        guard job.attempt == nil, job.status == .extracted, job.appliedRevision == nil, let candidate = try job.reviewedCandidate(),
              UUID(uuidString: candidate.proposal.componentId) == componentID, candidate.proposal.instrument == instrument,
              candidate.proposal.instrument.name.utf8.elementsEqual(instrument.name.utf8),
              candidate.proposal.instrument.administrationLanguages?.map({ Data($0.utf8) })
                  == instrument.administrationLanguages?.map({ Data($0.utf8) }),
              candidate.questionnaireDigest == FHIRValidationClient.digest(Data(instrument.data.questionnaire.utf8)),
              validatorIdentity != nil, candidate.validatorIdentity == validatorIdentity, candidate.validation == .valid,
              candidate.proposal.unresolved.isEmpty, !candidate.evidence.isEmpty,
              candidate.evaluator == QuestionnaireScenarios.evaluator, candidate.evidence.count == candidate.proposal.scenarios.count,
              zip(candidate.evidence, candidate.proposal.scenarios).allSatisfy({ evidence, scenario in
                  evidence.status == .valid && evidence.validatorIdentity == validatorIdentity && evidence.behaviorMatched
                      && evidence.responseDigest == FHIRValidationClient.digest(Data(scenario.response.utf8))
              }) else {
            throw ServerError.conflict("Update requires the reviewed instrument and passing candidate evidence")
        }
        try Self.requireFresh(until: candidate.expiresAt)
        return (job, min(candidate.expiresAt, job.workUntil))
    }
}
