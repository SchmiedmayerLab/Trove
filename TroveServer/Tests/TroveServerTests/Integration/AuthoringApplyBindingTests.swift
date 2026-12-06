// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


extension AuthoringJobTests {
    static func verifyReplacement(
        study: Study, jobID: UUID, proposal: Components.Schemas.AuthoringCandidateInput, in app: Application
    ) async throws -> String {
        let studyID = try study.requireId()
        let componentID = try proposal.componentId.requireId()
        let service = app.grove[StudyService.self]
        let original = try await service.readAuthoringJob(studyID: studyID, id: jobID, cancel: false)
        let originalSHA256 = try #require(original.reviewSHA256)
        let originalStored = try #require(try await AuthoringJobRecord.find(jobID, on: app.db)?.candidate)
        #expect(originalSHA256 == FHIRValidationClient.digest(originalStored))

        // The questionnaire and target are unchanged. Only the reviewed scenarios and their evidence swap order.
        var revisedProposal = proposal
        revisedProposal.scenarios.reverse()
        let replacement = try await service.createAuthoringCandidate(studyID: studyID, id: jobID, proposal: revisedProposal)
        let replacementSHA256 = try #require(replacement.reviewSHA256)
        let replacementStored = try #require(try await AuthoringJobRecord.find(jobID, on: app.db)?.candidate)
        #expect(replacementSHA256 == FHIRValidationClient.digest(replacementStored))
        #expect(replacementSHA256 != originalSHA256)
        #expect(replacement.baseRevision == original.baseRevision)
        #expect(replacement.candidate?.questionnaireDigest == original.candidate?.questionnaireDigest)
        #expect(replacement.candidate?.evidence.map(\.responseDigest) == original.candidate?.evidence.reversed().map(\.responseDigest))

        let before = try #require(try await Component.find(componentID, on: app.db))
        do {
            _ = try await app.grove[ComponentService.self].replaceQuestionnaire(
                studyID: studyID,
                id: componentID,
                expectedRevision: study.draftRevision,
                name: proposal.instrument.name,
                content: proposal.instrument.data,
                administrationLanguages: proposal.instrument.administrationLanguages,
                authoringReview: (jobID, originalSHA256)
            )
            Issue.record("A replaced review was accepted")
        } catch let error as ServerError {
            #expect(error.status == .conflict)
        }
        let after = try #require(try await Component.find(componentID, on: app.db))
        #expect(after.name == before.name && after.data == before.data)
        #expect(try await Study.find(studyID, on: app.db)?.draftRevision == study.draftRevision)
        #expect(try await AuthoringJobRecord.find(jobID, on: app.db)?.appliedRevision == nil)
        try await verifyAdministrationSpelling(
            study: study, jobID: jobID, componentID: componentID, storedReview: replacementStored, in: app
        )
        return replacementSHA256
    }

    private static func verifyAdministrationSpelling(
        study: Study, jobID: UUID, componentID: UUID, storedReview: Data, in app: Application
    ) async throws {
        let job = try #require(try await AuthoringJobRecord.find(jobID, on: app.db))
        let service = app.grove[StudyService.self]
        var candidate = try #require(try job.reviewedCandidate())
        // The request model accepts this spelling. Swift treats the Kelvin sign and K as canonically equal.
        candidate.proposal.instrument.administrationLanguages = ["en-\u{212A}"]
        let reviewedBytes = try JSONEncoder().encode(candidate)
        job.candidate = reviewedBytes
        try await job.update(on: app.db)
        var requested = candidate.proposal.instrument
        requested.administrationLanguages = ["en-K"]
        try #require(requested == candidate.proposal.instrument)
        let update = ReviewedAuthoringUpdate(
            jobID: jobID, sha256: FHIRValidationClient.digest(reviewedBytes), componentID: componentID, instrument: requested
        )
        do {
            try await service.editDraft(id: study.requireId(), expectedRevision: study.draftRevision, candidate: update) { _, _ in
                Issue.record("Apply reached the draft write with different administration language bytes")
            }
            Issue.record("Apply accepted different administration language bytes")
        } catch let error as ServerError {
            #expect(error.status == .conflict)
        }
        #expect(try await Study.find(study.requireId(), on: app.db)?.draftRevision == study.draftRevision)
        #expect(try await AuthoringJobRecord.find(jobID, on: app.db)?.appliedRevision == nil)
        job.candidate = storedReview
        try await job.update(on: app.db)
    }

    @Test(arguments: [false, true])
    func questionnairePUTRejectsAnUnpairedAuthoringHeader(hasJobID: Bool) async throws {
        try await TestApp.withApp { app, token in
            let study = try await Self.study(in: app)
            let studyID = try study.requireId()
            let component = try await ComponentFixtures.createQuestionnaireComponent(on: app.db, studyId: studyID)
            let componentID = try component.requireId()
            let token = try #require(token)
            let instrument = try Self.weeklyProposal().instrument
            try await app.test(.PUT, "\(apiBasePath)/studies/\(studyID)/components/questionnaire/\(componentID)", beforeRequest: { request in
                request.bearerAuth(token)
                request.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision.uuidString)\"")
                if hasJobID {
                    request.headers.replaceOrAdd(name: "Trove-Authoring-Job-ID", value: UUID().uuidString)
                } else {
                    request.headers.replaceOrAdd(name: "Trove-Authoring-Review-SHA256", value: String(repeating: "a", count: 64))
                }
                try request.encodeJSONBody(instrument)
            }) { response in
                #expect(response.status == .badRequest)
            }
            #expect(try await Study.find(studyID, on: app.db)?.draftRevision == study.draftRevision)
            #expect(try await Component.find(componentID, on: app.db)?.data == component.data)
        }
    }
}
