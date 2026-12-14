// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import ArgumentParser
import Crypto
import Foundation
import TroveAPIClient


struct HostedCandidate: AsyncParsableCommand {
    struct Receipt: Encodable, Equatable {
        let id: UUID
        let studyId: UUID
        let baseRevision: UUID
        let componentId: UUID
        let status: Components.Schemas.AuthoringState
        let questionnaireDigest: String
        let reviewSHA256: String
    }

    static let configuration = CommandConfiguration(
        commandName: "hosted-candidate",
        abstract: "Generate a candidate through an approved inference connection.",
        discussion: "After an uncertain attempt, run trove job get to inspect the current saved review. Keep the original request ID for any retry."
    )

    @OptionGroup var connection: ConnectionOptions
    @Argument(transform: CLIInput.uuid) var job: UUID
    @Option(transform: CLIInput.uuid) var study: UUID
    @Option(transform: CLIInput.uuid) var revision: UUID
    @Option(transform: CLIInput.uuid) var component: UUID
    @Option(name: .customLong("connection"), transform: CLIInput.uuid) var inferenceConnection: UUID
    @Option(name: .customLong("request-id"), help: "Stable ID for this generation attempt.", transform: CLIInput.uuid) var requestID: UUID

    var recoveryHint: String {
        "Run trove job get \(job.uuidString) --study \(study.uuidString) with the same connection options. "
            + "The saved review may be from an earlier attempt. Keep request ID \(requestID.uuidString) for any retry."
    }

    func run() async throws {
        let client = try await connection.client(budget: .hostedCandidateReview)
        let input = Components.Schemas.HostedAuthoringCandidateInput(
            requestId: requestID.uuidString, connectionId: inferenceConnection.uuidString, componentId: component.uuidString
        )
        try CLIInput.write(try await client.createHostedCandidate(study: study, job: job, revision: revision, input: input))
    }
}


extension AuthoringClient {
    func createHostedCandidate(
        study: UUID, job: UUID, revision: UUID, input: Components.Schemas.HostedAuthoringCandidateInput
    ) async throws -> HostedCandidate.Receipt {
        guard let expectedComponent = UUID(uuidString: input.componentId) else { throw CLIError.invalidInput }
        return try await request(revision: revision) { client in
            let response = try await client.createHostedAuthoringCandidate(.init(
                path: .init(studyId: study.uuidString, jobId: job.uuidString),
                headers: .init(ifMatch: CLIInput.revisionHeader(revision)),
                body: .json(input)
            )).ok.body.json
            guard UUID(uuidString: response.id) == job,
                  UUID(uuidString: response.studyId) == study,
                  UUID(uuidString: response.baseRevision) == revision,
                  response.status == .extracted,
                  let reviewDigest = response.reviewSHA256,
                  Self.isSHA256(reviewDigest),
                  let candidate = response.candidate,
                  UUID(uuidString: candidate.proposal.componentId) == expectedComponent else { throw CLIError.requestFailed }
            let questionnaire = Data(candidate.proposal.instrument.data.questionnaire.utf8)
            let digest = SHA256.hash(data: questionnaire).map { String(format: "%02x", $0) }.joined()
            guard candidate.questionnaireDigest == digest else { throw CLIError.requestFailed }
            return .init(
                id: job,
                studyId: study,
                baseRevision: revision,
                componentId: expectedComponent,
                status: response.status,
                questionnaireDigest: candidate.questionnaireDigest,
                reviewSHA256: reviewDigest
            )
        }
    }
}
