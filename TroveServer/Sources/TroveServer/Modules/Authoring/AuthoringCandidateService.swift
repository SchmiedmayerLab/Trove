// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import TroveAPIServer


extension StudyService {
    private static func sameProposal(
        _ lhs: Components.Schemas.AuthoringCandidateInput, _ rhs: Components.Schemas.AuthoringCandidateInput
    ) throws -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(lhs) == encoder.encode(rhs)
    }

    private static func requireCandidateClaim(_ job: AuthoringJobRecord, attempt: UUID) throws {
        try job.requireOpen()
        guard job.status == .extracted, job.appliedRevision == nil, job.attempt == attempt,
              let deadline = job.leaseUntil, deadline > Date() else {
            throw ServerError.conflict("Candidate review superseded or cancelled")
        }
    }

    /// Whether the job already holds a current review of exactly this proposal. Another proposal replaces it.
    private func completedReview(_ job: AuthoringJobRecord, proposal: Components.Schemas.AuthoringCandidateInput) throws -> Bool {
        guard let stored = try job.reviewedCandidate(), try Self.sameProposal(stored.proposal, proposal) else {
            return false
        }
        return stored.expiresAt > Date() && stored.evaluator == QuestionnaireScenarios.evaluator
            && stored.validatorIdentity == authoringValidator.expectedIdentity
            && stored.validation != .unavailable && !stored.evidence.contains { $0.status == .unavailable }
    }

    func createAuthoringCandidate(
        studyID: UUID, id: UUID, proposal: Components.Schemas.AuthoringCandidateInput
    ) async throws -> Components.Schemas.AuthoringJob {
        try await createAuthoringCandidate(studyID: studyID, id: id, proposal: proposal, hosted: nil)
    }

    func createHostedAuthoringCandidate(
        _ hosted: HostedCandidateContext, proposal: Components.Schemas.AuthoringCandidateInput
    ) async throws -> Components.Schemas.AuthoringJob {
        let target = hosted.claim.binding.target
        return try await createAuthoringCandidate(studyID: target.studyID, id: target.jobID, proposal: proposal, hosted: hosted)
    }

    private func createAuthoringCandidate(
        studyID: UUID, id: UUID, proposal: Components.Schemas.AuthoringCandidateInput, hosted: HostedCandidateContext?
    ) async throws -> Components.Schemas.AuthoringJob {
        let componentID = try proposal.componentId.requireId()
        try Self.requireHostedTarget(hosted, studyID: studyID, jobID: id, componentID: componentID)
        let hostedAccess = try await prepareHostedCandidateAccess(hosted)
        let attempt = UUID()
        typealias Job = Components.Schemas.AuthoringJob
        let existing: Job? = try await authoringTransaction(studyID: studyID, permission: .edit) { study, owner, database in
            try await Self.lockHostedCandidateJob(hosted, owner: owner, on: database)
            let job = try await Self.job(id: id, study: studyID, owner: owner, on: database)
            try study.requireDraftRevision(job.baseRevision)
            guard job.status == .extracted else { throw ServerError.conflict("Job requires extracted passages") }
            try job.requireOpen()
            _ = try job.verifiedSource()
            guard job.leaseUntil.map({ $0 <= Date() }) ?? true else { throw ServerError.conflict("Candidate review in progress") }
            try await self.requireHostedCandidate(hostedAccess, study: study, job: job, on: database)
            if try self.completedReview(job, proposal: proposal) {
                if job.attempt != nil || job.leaseUntil != nil {
                    job.attempt = nil
                    job.leaseUntil = nil
                    try await job.update(on: database)
                }
                return try .init(job.response(), job, .authoringJobDisclosure)
            }
            guard try await ComponentRepository(database: database).find(id: componentID, studyId: studyID)?.type == .questionnaire else {
                throw ServerError.notFound("Questionnaire component not found")
            }
            _ = try QuestionnaireAdministration.resolve(proposal.instrument.administrationLanguages, questionnaire: proposal.instrument.data)
            try AuthoringCitations.check(proposal, passages: job.response().passages ?? [])
            job.attempt = attempt
            job.leaseUntil = Date().addingTimeInterval(180)
            try await job.update(on: database)
            return try .init(nil, job, .authoringJobCandidate)
        }
        if let existing {
            return existing
        }
        do {
            let candidate = try await evaluateProposal(proposal) {
                try Task.checkCancellation()
                try await self.updateCandidateLease(studyID: studyID, id: id, attempt: attempt, release: false)
            }
            return try await finishCandidate(candidate, studyID: studyID, id: id, attempt: attempt, hosted: hosted)
        } catch {
            // A cancelled or inaccessible job already dropped its claim or will expire.
            try? await updateCandidateLease(studyID: studyID, id: id, attempt: attempt, release: true)
            throw error
        }
    }

    private func finishCandidate(
        _ candidate: Components.Schemas.AuthoringCandidate, studyID: UUID, id: UUID, attempt: UUID, hosted: HostedCandidateContext?
    ) async throws -> Components.Schemas.AuthoringJob {
        let hostedAccess = try await prepareHostedCandidateAccess(hosted)
        let encoded = try JSONEncoder().encode(candidate)
        return try await authoringTransaction(studyID: studyID, permission: .edit) { study, owner, database in
            try await Self.lockHostedCandidateJob(hosted, owner: owner, on: database)
            let job = try await Self.job(id: id, study: studyID, owner: owner, on: database)
            try study.requireDraftRevision(job.baseRevision)
            try Self.requireCandidateClaim(job, attempt: attempt)
            try await self.requireHostedCandidate(hostedAccess, study: study, job: job, on: database)
            try Self.requireCandidateClaim(job, attempt: attempt)
            job.attempt = nil
            job.leaseUntil = nil
            try ReviewedAuthoringUpdate.requireFresh(until: candidate.expiresAt)
            job.candidate = encoded
            try await job.update(on: database)
            return try .init(job.response(), job, .authoringJobCandidate, alsoDiscloses: true)
        }
    }

    private func updateCandidateLease(studyID: UUID, id: UUID, attempt: UUID, release: Bool) async throws {
        let _: Void = try await authoringTransaction(studyID: studyID, permission: .edit) { study, owner, database in
            let job = try await Self.job(id: id, study: studyID, owner: owner, on: database)
            try study.requireDraftRevision(job.baseRevision)
            try Self.requireCandidateClaim(job, attempt: attempt)
            job.attempt = release ? nil : attempt
            job.leaseUntil = release ? nil : Date().addingTimeInterval(180)
            try await job.update(on: database)
            return try .init((), job, .authoringJobCandidate)
        }
    }

    func preflightHostedCorrection(_ correction: HostedAuthoringCorrection) async throws {
        let preview = try correction.validationPreview()
        guard preview.unresolved.isEmpty else { throw HostedAuthoringInference.Rejection.invalidProposal }
        let evaluated = try await evaluateProposal(preview, beforeValidation: { try Task.checkCancellation() })
        guard evaluated.validation == .valid, evaluated.evidence.allSatisfy({ $0.behaviorMatched && $0.status == .valid }) else {
            throw HostedAuthoringInference.Rejection.invalidProposal
        }
    }

    private func evaluateProposal(
        _ proposal: Components.Schemas.AuthoringCandidateInput, beforeValidation: () async throws -> Void
    ) async throws -> Components.Schemas.AuthoringCandidate {
        let bytes = Data(proposal.instrument.data.questionnaire.utf8)
        let matched = try AuthoringBehaviorReview.evaluate(proposal.scenarios, questionnaire: bytes)
        try await beforeValidation()
        let started = Date()
        let validation = try await QuestionnaireValidationService(validator: authoringValidator).validate(bytes: bytes, evaluationInstant: started)
        let deadline = min(started.addingTimeInterval(3600), validation.evidence?.validUntil ?? .distantFuture)
        var candidate = Components.Schemas.AuthoringCandidate(
            proposal: proposal,
            questionnaireDigest: validation.sha256,
            expiresAt: deadline,
            evaluator: QuestionnaireScenarios.evaluator,
            validatorIdentity: validation.validatorIdentity,
            diagnostics: validation.diagnostics,
            validation: validation.status,
            evidence: []
        )
        let pair = QuestionnaireResponseValidationService(validator: authoringValidator)
        for (scenario, behaviorMatched) in zip(proposal.scenarios, matched) {
            try await beforeValidation()
            let result = try await pair.validate(questionnaire: bytes, response: Data(scenario.response.utf8))
            var diagnostics = result.diagnostics
            if !behaviorMatched {
                diagnostics.append(.trove(
                    "authoring-behavior", path: "", message: "Scenario item states differ from the reviewed expectations or could not be evaluated."
                ))
            }
            candidate.evidence.append(.init(
                responseDigest: result.responseSHA256,
                diagnostics: diagnostics,
                behaviorMatched: behaviorMatched,
                status: result.status,
                validatorIdentity: result.validatorIdentity
            ))
        }
        return candidate
    }
}
