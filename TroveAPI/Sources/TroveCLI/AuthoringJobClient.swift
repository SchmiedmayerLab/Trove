//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIClient


extension AuthoringClient {
    static func isSHA256(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func createJob(
        study: UUID, revision: UUID, delegation: UUID?, source: Components.Schemas.AuthoringSourceInput
    ) async throws -> Components.Schemas.AuthoringJob {
        try await request(revision: revision) { client in
            try await client.createAuthoringJob(.init(
                path: .init(studyId: study.uuidString),
                headers: .init(troveDelegationID: delegation?.uuidString, ifMatch: CLIInput.revisionHeader(revision)),
                body: .json(source)
            )).ok.body.json
        }
    }

    func getJob(study: UUID, job: UUID, delegation: UUID?) async throws -> Components.Schemas.AuthoringJob {
        try await request(revision: nil) { client in
            let response = try await client.getAuthoringJob(.init(
                path: .init(studyId: study.uuidString, jobId: job.uuidString),
                headers: .init(troveDelegationID: delegation?.uuidString)
            )).ok.body.json
            guard UUID(uuidString: response.id) == job, UUID(uuidString: response.studyId) == study else {
                throw CLIError.requestFailed
            }
            return response
        }
    }

    func cancelJob(study: UUID, job: UUID, delegation: UUID?) async throws -> Components.Schemas.AuthoringJob {
        try await request(revision: nil) { client in
            try await client.cancelAuthoringJob(.init(
                path: .init(studyId: study.uuidString, jobId: job.uuidString),
                headers: .init(troveDelegationID: delegation?.uuidString)
            )).ok.body.json
        }
    }

    func extractJob(study: UUID, job: UUID, delegation: UUID?) async throws -> Components.Schemas.AuthoringJob {
        try await request(revision: nil) { client in
            try await client.extractAuthoringJob(.init(
                path: .init(studyId: study.uuidString, jobId: job.uuidString),
                headers: .init(troveDelegationID: delegation?.uuidString)
            )).ok.body.json
        }
    }

    func createCandidate(
        study: UUID, job: UUID, delegation: UUID?, proposal: Components.Schemas.AuthoringCandidateInput
    ) async throws -> Components.Schemas.AuthoringJob {
        try await request(revision: nil) { client in
            try await client.createAuthoringCandidate(.init(
                path: .init(studyId: study.uuidString, jobId: job.uuidString),
                headers: .init(troveDelegationID: delegation?.uuidString),
                body: .json(proposal)
            )).ok.body.json
        }
    }

    func applyCandidate( // swiftlint:disable:this function_parameter_count
        study: UUID, job: UUID, revision: UUID, digest: String, reviewSHA256: String, delegation: UUID?
    ) async throws -> Components.Schemas.QuestionnaireComponentResponse {
        guard Self.isSHA256(reviewSHA256) else {
            throw CLIError.invalidInput
        }
        let reviewed = try await getJob(study: study, job: job, delegation: delegation)
        guard UUID(uuidString: reviewed.id) == job, UUID(uuidString: reviewed.studyId) == study,
              UUID(uuidString: reviewed.baseRevision) == revision, let candidate = reviewed.candidate,
              reviewed.reviewSHA256 == reviewSHA256, candidate.questionnaireDigest == digest else {
            throw CLIError.invalidInput
        }
        guard let component = UUID(uuidString: candidate.proposal.componentId) else {
            throw CLIError.requestFailed
        }
        return try await request(revision: revision) { client in
            let result = try await client.putStudiesStudyIdComponentsQuestionnaireComponentId(.init(
                path: .init(studyId: study.uuidString, componentId: candidate.proposal.componentId),
                headers: .init(
                    troveDelegationID: delegation?.uuidString,
                    troveAuthoringJobID: job.uuidString,
                    troveAuthoringReviewSHA256: reviewSHA256,
                    ifMatch: CLIInput.revisionHeader(revision)
                ),
                body: .json(candidate.proposal.instrument)
            )).ok.body.json
            guard UUID(uuidString: result.id) == component,
                  result.name.utf8.elementsEqual(candidate.proposal.instrument.name.utf8),
                  result.sha256 == digest,
                  candidate.proposal.instrument.administrationLanguages.map({ $0 == result.administrationLanguages }) ?? true,
                  result.data.questionnaire.utf8.elementsEqual(candidate.proposal.instrument.data.questionnaire.utf8) else {
                throw CLIError.requestFailed
            }
            return result
        }
    }
}
