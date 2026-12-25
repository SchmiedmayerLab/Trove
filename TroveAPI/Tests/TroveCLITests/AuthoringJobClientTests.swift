//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import ArgumentParser
import Foundation
import HTTPTypes
import Testing
import TroveAPIClient


#if canImport(FoundationNetworking)
import FoundationNetworking


#endif
@testable import TroveCLI


struct AuthoringJobClientTests {
    enum ApplySelection: CaseIterable {
        case matching
        case malformedReview
        case missingReview
        case replacedReview
        case wrongQuestionnaire
        case wrongRevision
        case invalidComponent
        case changedResponseBytes
        case changedLanguages
    }

    enum HostedReviewDefect: CaseIterable {
        case missingCandidate, wrongComponent, missingDigest, malformedDigest, wrongQuestionnaireDigest, cancelled
    }

    private static let exactQuestionnaireDigest = "257c1be96ae69f4b01c2c69bdb6d78605f59175819fb007d0bf245bf48444c4a"

    private let study = UUID()
    private let revision = UUID()
    private let delegation = UUID()

    private func client(_ transport: AuthoringTransport) throws -> AuthoringClient {
        let url = try #require(URL(string: "https://research.example/api/v0"))
        return AuthoringClient(serverURL: url, token: "synthetic-test-credential", transport: transport)
    }

    @Test
    func hostedCandidateSendsTheSelectedTargetAndRequestWithoutDelegation() async throws {
        let job = UUID()
        let input = Components.Schemas.HostedAuthoringCandidateInput(
            requestId: UUID().uuidString, connectionId: UUID().uuidString, componentId: UUID().uuidString
        )
        let arguments = [
            job.uuidString, "--study", study.uuidString, "--revision", revision.uuidString,
            "--component", input.componentId, "--connection", input.connectionId, "--request-id", input.requestId,
            "--server", "https://research.example/api/v0"
        ]
        #expect(try HostedCandidate.parse(arguments).requestID.uuidString == input.requestId)
        #expect(throws: (any Error).self) { try HostedCandidate.parse(arguments + ["--delegation", delegation.uuidString]) }

        var jobReply = reviewedJob(
            job, target: input.componentId, instrument: .init(name: "Reviewed", data: .init(questionnaire: "{ }"))
        )
        jobReply.reviewSHA256 = String(repeating: "a", count: 64)
        jobReply.candidate?.questionnaireDigest = Self.exactQuestionnaireDigest
        let headers: HTTPFields = [.contentType: "application/json", .cacheControl: "no-store"]
        let transport = try AuthoringTransport(response: jobReply, headers: headers)
        let client = try client(transport)
        let receipt = try await client.createHostedCandidate(study: study, job: job, revision: revision, input: input)
        try assertHostedReceipt(receipt, matches: jobReply, target: input.componentId)
        let records = await transport.records
        try #require(records.count == 1)
        let record = records[0]
        #expect(record.request.method == .post)
        #expect(record.request.path == "/studies/\(study.uuidString)/authoring-jobs/\(job.uuidString)/hosted-candidate")
        #expect(record.request.headerFields[.authorization] == "Bearer synthetic-test-credential")
        #expect(record.request.headerFields[.ifMatch] == CLIInput.revisionHeader(revision))
        #expect(record.request.headerFields[try #require(HTTPField.Name("Trove-Delegation-ID"))] == nil)
        #expect(try JSONDecoder().decode(Components.Schemas.HostedAuthoringCandidateInput.self, from: record.body) == input)
        await #expect(throws: CLIError.requestFailed) {
            try await client.createHostedCandidate(study: study, job: UUID(), revision: revision, input: input)
        }
    }

    @Test(arguments: HostedReviewDefect.allCases)
    func hostedCandidateRejectsIncompleteReview(defect: HostedReviewDefect) async throws {
        let job = UUID()
        let input = Components.Schemas.HostedAuthoringCandidateInput(
            requestId: UUID().uuidString, connectionId: UUID().uuidString, componentId: UUID().uuidString
        )
        let target = defect == .wrongComponent ? UUID().uuidString : input.componentId
        var reply = reviewedJob(job, target: target, instrument: .init(name: "Reviewed", data: .init(questionnaire: "{ }")))
        reply.reviewSHA256 = String(repeating: "a", count: 64)
        reply.candidate?.questionnaireDigest = Self.exactQuestionnaireDigest
        switch defect {
        case .missingCandidate: reply.candidate = nil
        case .wrongComponent: break
        case .missingDigest: reply.reviewSHA256 = nil
        case .malformedDigest: reply.reviewSHA256 = String(repeating: "G", count: 64)
        case .wrongQuestionnaireDigest:
            reply.candidate?.questionnaireDigest = "44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a"
        case .cancelled: reply.status = .cancelled
        }
        let transport = try AuthoringTransport(response: reply, headers: [.contentType: "application/json", .cacheControl: "no-store"])
        let client = try client(transport)
        await #expect(throws: CLIError.requestFailed) {
            try await client.createHostedCandidate(study: study, job: job, revision: revision, input: input)
        }
    }

    @Test
    func jobRequestsCarryTheReviewedRevisionDocumentAndDelegation() async throws {
        let job = UUID()
        let proposal = Components.Schemas.AuthoringCandidateInput(
            componentId: UUID().uuidString,
            instrument: .init(name: "Reviewed", data: .init(questionnaire: #"{"resourceType":"Questionnaire"}"#)),
            citations: [.init(linkId: "visit", language: "en", location: "line:1", quote: "Did you visit a café?")],
            unresolved: [],
            scenarios: [
                .init(
                    name: "Completed",
                    response: #"{"resourceType":"QuestionnaireResponse"}"#,
                    expected: [.init(path: "visit", instance: [], state: .enabled)]
                )
            ]
        )
        let reply = Components.Schemas.AuthoringJob(
            id: job.uuidString, studyId: study.uuidString, baseRevision: revision.uuidString, format: .text, sourceDigest: "source", status: .queued
        )
        let transport = try AuthoringTransport(response: reply)
        let client = try client(transport)
        let encoded = Data("Did you visit a café?".utf8).base64EncodedString()
        let source = Components.Schemas.AuthoringSourceInput(requestId: UUID().uuidString, format: .text, sourceBase64: encoded)
        _ = try await client.createJob(study: study, revision: revision, delegation: delegation, source: source)
        #expect(try await client.getJob(study: study, job: job, delegation: delegation) == reply)
        _ = try await client.extractJob(study: study, job: job, delegation: delegation)
        _ = try await client.createCandidate(study: study, job: job, delegation: delegation, proposal: proposal)
        _ = try await client.cancelJob(study: study, job: job, delegation: delegation)
        let records = await transport.records
        try #require(records.count == 5)
        let base = "/studies/\(study.uuidString)/authoring-jobs"
        let jobPath = "\(base)/\(job.uuidString)"
        #expect(records.map(\.request.path) == [base, jobPath, "\(jobPath)/extraction", "\(jobPath)/candidate", "\(jobPath)/cancel"])
        #expect(records.map(\.request.method) == [.post, .get, .post, .post, .post])
        #expect(records.map { $0.request.headerFields[.ifMatch] } == [CLIInput.revisionHeader(revision), nil, nil, nil, nil])
        #expect(records.allSatisfy { $0.request.headerFields[.authorization] == "Bearer synthetic-test-credential" })
        let delegationHeader = try #require(HTTPField.Name("Trove-Delegation-ID"))
        #expect(records.allSatisfy { $0.request.headerFields[delegationHeader] == delegation.uuidString })
        #expect(try JSONDecoder().decode(Components.Schemas.AuthoringSourceInput.self, from: records[0].body) == source)
        let sent = try JSONDecoder().decode(Components.Schemas.AuthoringCandidateInput.self, from: records[3].body)
        #expect(sent == proposal)
    }

    @Test
    func applyRequiresExplicitReviewSHA256() throws {
        let arguments = [
            UUID().uuidString, "--study", study.uuidString, "--revision", revision.uuidString, "--digest", "questionnaire",
            "--server", "https://research.example/api/v0"
        ]
        let reviewSHA256 = String(repeating: "a", count: 64)
        #expect(throws: (any Error).self) { try ApplyCandidate.parse(arguments) }
        let command = try ApplyCandidate.parse(arguments + ["--review-sha256", reviewSHA256])
        #expect(command.reviewSHA256 == reviewSHA256)
    }

    @Test(arguments: ApplySelection.allCases)
    func applyUsesTheReviewedRevisionAndCandidate(selection: ApplySelection) async throws {
        let job = UUID()
        let target = UUID().uuidString
        let instrument = Components.Schemas.QuestionnaireComponentInput(
            name: "Reviewed", data: .init(questionnaire: "{}"), administrationLanguages: ["en-US", "de"]
        )
        let reviewSHA256 = String(repeating: "a", count: 64)
        var reviewed = reviewedJob(job, target: target, instrument: instrument)
        reviewed.reviewSHA256 = selection == .missingReview ? nil : reviewSHA256
        if selection == .replacedReview {
            reviewed.reviewSHA256 = String(repeating: "b", count: 64)
            reviewed.candidate?.proposal.componentId = UUID().uuidString
        }
        if selection == .invalidComponent {
            reviewed.candidate?.proposal.componentId = "invalid"
        }
        let transport = try AuthoringTransport(response: reviewed)
        let output = appliedQuestionnaire(target: target, instrument: instrument, selection: selection)
        try await transport.respond(to: Operations.PutStudiesStudyIdComponentsQuestionnaireComponentId.id, with: output)
        let client = try client(transport)
        let apply: () async throws -> Components.Schemas.QuestionnaireComponentResponse = {
            try await client.applyCandidate(
                study: study,
                job: job,
                revision: selection == .wrongRevision ? UUID() : revision,
                digest: selection == .wrongQuestionnaire ? "different" : "reviewed",
                reviewSHA256: selection == .malformedReview ? reviewSHA256.uppercased() : reviewSHA256,
                delegation: delegation
            )
        }
        switch selection {
        case .matching:
            #expect(try await apply() == output)
            try checkUpdate(await transport.records, job: job, target: target, instrument: instrument, reviewSHA256: reviewSHA256)
        case .malformedReview:
            await #expect(throws: CLIError.invalidInput) { try await apply() }
            #expect(await transport.records.isEmpty)
        case .missingReview, .replacedReview, .wrongQuestionnaire, .wrongRevision:
            await #expect(throws: CLIError.invalidInput) { try await apply() }
            #expect(await transport.records.count == 1)
        case .invalidComponent, .changedResponseBytes, .changedLanguages:
            await #expect(throws: CLIError.requestFailed) { try await apply() }
            #expect(await transport.records.count == (selection == .invalidComponent ? 1 : 2))
        }
    }

    @Test(arguments: [401, 403, 409, 412])
    func jobFailuresPreserveHTTPStatus(status: Int) async throws {
        let transport = try AuthoringTransport(response: ["message": "private server content"], status: status)
        await #expect(throws: CLIError.httpStatus(status)) {
            try await client(transport).cancelJob(study: study, job: UUID(), delegation: nil)
        }
        let request = try #require(await transport.records.first?.request)
        #expect(request.headerFields[try #require(HTTPField.Name("Trove-Delegation-ID"))] == nil)
    }

    private func checkUpdate(
        _ requests: [AuthoringTransport.Record],
        job: UUID,
        target: String,
        instrument: Components.Schemas.QuestionnaireComponentInput,
        reviewSHA256: String
    ) throws {
        #expect(requests.count == 2)
        let update = try #require(requests.last)
        #expect(update.request.method == .put)
        #expect(update.request.path == "/studies/\(study.uuidString)/components/questionnaire/\(target)")
        #expect(update.request.headerFields[.ifMatch] == CLIInput.revisionHeader(revision))
        let delegationHeader = try #require(HTTPField.Name("Trove-Delegation-ID"))
        #expect(requests.allSatisfy { $0.request.headerFields[delegationHeader] == delegation.uuidString })
        #expect(update.request.headerFields[try #require(HTTPField.Name("Trove-Authoring-Job-ID"))] == job.uuidString)
        #expect(update.request.headerFields[try #require(HTTPField.Name("Trove-Authoring-Review-SHA256"))] == reviewSHA256)
        #expect(try JSONDecoder().decode(Components.Schemas.QuestionnaireComponentInput.self, from: update.body) == instrument)
    }

    private func appliedQuestionnaire(
        target: String, instrument: Components.Schemas.QuestionnaireComponentInput, selection: ApplySelection
    ) -> Components.Schemas.QuestionnaireComponentResponse {
        Components.Schemas.QuestionnaireComponentResponse(
            id: target,
            name: instrument.name,
            data: selection == .changedResponseBytes ? .init(questionnaire: "{ }") : instrument.data,
            translationLanguages: [],
            sha256: "reviewed",
            administrationLanguages: selection == .changedLanguages ? ["en-US"] : ["en-US", "de"],
            languageApprovals: []
        )
    }

    private func reviewedJob(
        _ job: UUID, target: String, instrument: Components.Schemas.QuestionnaireComponentInput
    ) -> Components.Schemas.AuthoringJob {
        .init(
            id: job.uuidString,
            studyId: study.uuidString,
            baseRevision: revision.uuidString,
            format: .text,
            sourceDigest: "source",
            status: .extracted,
            candidate: .init(
                proposal: .init(componentId: target, instrument: instrument, citations: [], unresolved: [], scenarios: []),
                questionnaireDigest: "reviewed",
                expiresAt: Date(timeIntervalSince1970: 3_200_000_000),
                evaluator: "fixture",
                diagnostics: [],
                validation: .valid,
                evidence: []
            )
        )
    }
}


extension AuthoringJobClientTests {
    @Test
    func candidateReviewHasABoundedTransportBudget() {
        let standard = ConnectionOptions.sessionConfiguration()
        let review = ConnectionOptions.sessionConfiguration(for: .candidateReview)
        let hosted = ConnectionOptions.sessionConfiguration(for: .hostedCandidateReview)
        #expect(standard.timeoutIntervalForRequest == 60)
        #expect(standard.timeoutIntervalForResource == URLSessionConfiguration.ephemeral.timeoutIntervalForResource)
        #expect(review.timeoutIntervalForRequest == 1_200)
        #expect(review.timeoutIntervalForResource == 1_200)
        #expect(hosted.timeoutIntervalForRequest == 1_320)
        #expect(hosted.timeoutIntervalForResource == 1_320)
    }

    private func assertHostedReceipt(
        _ receipt: HostedCandidate.Receipt, matches reply: Components.Schemas.AuthoringJob, target: String
    ) throws {
        #expect(receipt.id.uuidString == reply.id)
        #expect(receipt.studyId == study)
        #expect(receipt.baseRevision == revision)
        #expect(receipt.componentId.uuidString == target)
        #expect(receipt.status == reply.status)
        #expect(receipt.reviewSHA256 == reply.reviewSHA256)
        #expect(receipt.questionnaireDigest == reply.candidate?.questionnaireDigest)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt))
        let fields = try #require(json as? [String: Any])
        #expect(Set(fields.keys) == ["id", "studyId", "baseRevision", "componentId", "status", "questionnaireDigest", "reviewSHA256"])
    }

    @Test(arguments: [true, false])
    func jobReadRejectsAnotherStudyOrJob(wrongStudy: Bool) async throws {
        let requestedJob = UUID()
        let reply = Components.Schemas.AuthoringJob(
            id: (wrongStudy ? requestedJob : UUID()).uuidString,
            studyId: (wrongStudy ? UUID() : study).uuidString,
            baseRevision: revision.uuidString,
            format: .text,
            sourceDigest: "source",
            status: .queued
        )
        let transport = try AuthoringTransport(response: reply)
        await #expect(throws: CLIError.requestFailed) {
            try await client(transport).getJob(study: study, job: requestedJob, delegation: nil)
        }
    }
}
