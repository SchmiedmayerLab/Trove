// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


extension AuthoringJobTests {
    private actor ReviewHook {
        var requestCount = 0
        var operation: (@Sendable () async throws -> Void)?

        func install(_ operation: @escaping @Sendable () async throws -> Void) {
            self.operation = operation
        }

        func requested() async throws {
            requestCount += 1
            let next = operation
            operation = nil
            try await next?()
        }
    }

    @Test
    func storedSourceOnlyAllowsCancellationErasure() async throws {
        try await TestApp.withApp(grantorAuthority: Self.liveAuthority) { app, _ in
            let study = try await Self.study(in: app)
            let id = try study.requireId()
            let service = app.grove[StudyService.self]
            try await AuthContext.$current.withValue(Self.researcher("owner")) {
                let job = try await service.createAuthoringJob(
                    studyID: id, revision: study.draftRevision, input: .init(requestId: UUID().uuidString, format: .text, sourceBase64: "eA==")
                )
                let jobID = try job.id.requireId()
                let sql = try #require(app.db as? any SQLDatabase)
                let other = Data("other".utf8)
                await #expect(throws: (any Error).self) {
                    try await sql.raw("UPDATE authoring_jobs SET source_bytes = \(bind: other) WHERE id = \(bind: jobID)").run()
                }
                await #expect(throws: (any Error).self) {
                    try await sql.raw("UPDATE authoring_jobs SET source_digest = \(bind: FHIRValidationClient.digest(other)) WHERE id = \(bind: jobID)").run()
                }
                let cancelled = try await service.readAuthoringJob(studyID: id, id: jobID, cancel: true)
                #expect(cancelled.sourceDigest == FHIRValidationClient.digest(Data("x".utf8)))
                await #expect(throws: (any Error).self) {
                    try await sql.raw("UPDATE authoring_jobs SET source_bytes = \(bind: other), status = 'queued' WHERE id = \(bind: jobID)").run()
                }
            }
        }
    }

    @Test
    func cancellationDuringQuestionnaireValidationStopsScenarioRequests() async throws {
        let hook = ReviewHook()
        let validator = FHIRValidationClient(expectedIdentity: QuestionnaireWorkerReply.identity, sendForPurpose: { purpose, bytes in
            try await hook.requested()
            return (200, try QuestionnaireWorkerReply.body(for: bytes, purpose: purpose))
        })
        let extractor = AuthoringExtractor { _, _ in .synthetic(try Self.passages()) }
        try await TestApp.withApp(validator: validator, grantorAuthority: Self.liveAuthority, authoringExtractor: extractor) { app, _ in
            let bytes = try Data(contentsOf: Self.fixtures.appending(path: "weekly.json"))
            let proposal = try JSONDecoder().decode(Components.Schemas.AuthoringCandidateInput.self, from: bytes)
            let study = try await Self.study(in: app)
            let studyID = try study.requireId()
            let componentID = try proposal.componentId.requireId()
            let component = Component(studyId: studyID, data: .questionnaire(proposal.instrument.data), name: "Target", id: componentID)
            try await component.create(on: app.db)
            let service = app.grove[StudyService.self]
            try await AuthContext.$current.withValue(Self.researcher("owner")) {
                let job = try await service.createAuthoringJob(
                    studyID: studyID, revision: study.draftRevision, input: .init(requestId: UUID().uuidString, format: .text, sourceBase64: "eA==")
                )
                let id = try job.id.requireId()
                _ = try await service.extractAuthoringJob(studyID: studyID, id: id)
                await hook.install {
                    await #expect(throws: ServerError.self) {
                        try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: proposal)
                    }
                    _ = try await service.readAuthoringJob(studyID: studyID, id: id, cancel: true)
                }
                await #expect(throws: ServerError.self) { try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: proposal) }
                #expect(await hook.requestCount == 1)
                let cancelled = try await service.readAuthoringJob(studyID: studyID, id: id, cancel: false)
                #expect(cancelled.status == .cancelled && cancelled.candidate == nil)
            }
        }
    }
}
