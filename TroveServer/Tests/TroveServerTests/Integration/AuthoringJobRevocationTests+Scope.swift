// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


private actor DuringReview {
    private var action: (@Sendable () async throws -> Void)?
    private(set) var revoked = false
    private(set) var auditsAfterRevocation: Int?
    private(set) var responseValidationsAfterRevocation = 0

    func install(_ action: @escaping @Sendable () async throws -> Void) {
        self.action = action
    }

    /// Revokes during the first validation; later validations are counted.
    func validation(_ purpose: FHIRValidationClient.Purpose) async throws {
        if revoked {
            if purpose == .questionnaireResponse {
                responseValidationsAfterRevocation += 1
            }
            return
        }
        revoked = true
        try await action?()
    }

    func recordAudits(_ count: Int) {
        auditsAfterRevocation = count
    }
}


extension AuthoringJobRevocationTests {
    private static func input(_ text: String) -> Components.Schemas.AuthoringSourceInput {
        .init(requestId: UUID().uuidString, format: .text, sourceBase64: Data(text.utf8).base64EncodedString())
    }

    private static func audits(_ action: String, in app: Application) async throws -> [UUID] {
        let sql = try #require(app.db as? any SQLDatabase)
        let rows = try await sql.raw("SELECT target_id FROM audit_events WHERE action = \(bind: action)").all()
        return try rows.map { try $0.decode(column: "target_id", as: UUID.self) }
    }

    private static func auditTotal(_ app: Application) async throws -> Int {
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM audit_events").first())
        return try row.decode(column: "count", as: Int.self)
    }

    private static func create(_ text: String, as context: AuthContext, study: Study, in app: Application) async throws -> UUID {
        let job = try await AuthContext.$current.withValue(context) {
            try await app.grove[StudyService.self].createAuthoringJob(
                studyID: study.requireId(), revision: study.draftRevision, input: Self.input(text)
            )
        }
        return try job.id.requireId()
    }

    private static func record(_ text: String, as context: AuthContext, study: Study, in app: Application) async throws -> AuthoringJobRecord {
        try #require(try await AuthoringJobRecord.find(try await Self.create(text, as: context, study: study, in: app), on: app.db))
    }

    /// Stores the state an applied review leaves behind; the apply flow itself is covered by the authoring tests.
    private static func markApplied(_ jobID: UUID, in app: Application) async throws {
        let job = try #require(try await AuthoringJobRecord.find(jobID, on: app.db))
        job.status = .extracted
        job.passages = Data("[]".utf8)
        job.candidate = Data("{}".utf8)
        job.appliedRevision = UUID()
        try await job.update(on: app.db)
    }

    private static func timedProposal() throws -> Components.Schemas.AuthoringCandidateInput {
        var proposal = try AuthoringJobTests.weeklyProposal()
        let data = Data(proposal.instrument.data.questionnaire.utf8)
        var resource = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        resource["effectivePeriod"] = ["end": ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))]
        proposal.instrument.data = .init(questionnaire: String(decoding: try JSONSerialization.data(withJSONObject: resource), as: UTF8.self))
        return proposal
    }

    @Test
    func revocationEndsOnlyTheUnappliedJobsOfTheRevokedGrant() async throws {
        let extractor = AuthoringExtractor { bytes, _ in
            let text = String(decoding: bytes, as: UTF8.self)
            return text == "Unsupported" ? .unsupported : .synthetic([.init(location: "line:1", text: text)])
        }
        try await TestApp.withApp(grantorAuthority: AuthoringJobTests.liveAuthority, authoringExtractor: extractor) { app, _ in
            let study = try await AuthoringJobTests.study(in: app)
            let studyID = try study.requireId()
            let service = app.grove[StudyService.self]
            let grants = app.grove[DelegationService.self]
            let owner = AuthoringJobTests.researcher("grantor")
            let (revokedGrant, first) = try await AuthoringJobTests.delegate(grants, studyID: studyID, owner: owner)
            let (_, second) = try await AuthoringJobTests.delegate(grants, studyID: studyID, owner: owner)
            let queued = try await Self.create("Queued", as: first, study: study, in: app)
            let unsupported = try await Self.create("Unsupported", as: first, study: study, in: app)
            let applied = try await Self.create("Applied", as: first, study: study, in: app)
            let other = try await Self.create("Other grant", as: second, study: study, in: app)
            let unsupportedOutcome = try await AuthContext.$current.withValue(first) {
                try await service.extractAuthoringJob(studyID: studyID, id: unsupported)
            }
            #expect(unsupportedOutcome.status == .unsupported)
            try await Self.markApplied(applied, in: app)

            _ = try await AuthContext.$current.withValue(owner) { try await grants.revoke(studyID: studyID, delegationID: revokedGrant.id) }

            for id in [queued, unsupported] {
                let job = try #require(try await AuthoringJobRecord.find(id, on: app.db))
                #expect(job.status == .revoked && job.source == nil && job.revokedAt != nil)
            }
            #expect(Set(try await Self.audits("authoring.job.revoked", in: app)) == [queued, unsupported])
            let kept = try #require(try await AuthoringJobRecord.find(applied, on: app.db))
            #expect(kept.status == .extracted && kept.appliedRevision != nil && kept.source != nil && kept.revokedAt == nil)
            let untouched = try #require(try await AuthoringJobRecord.find(other, on: app.db))
            #expect(untouched.status == .queued && untouched.source != nil && untouched.revokedAt == nil)
            let otherOutcome = try await AuthContext.$current.withValue(second) {
                try await service.extractAuthoringJob(studyID: studyID, id: other)
            }
            #expect(otherOutcome.status == .extracted)
        }
    }

    @Test
    func repeatedDelegatedRequestReturnsNothingAfterRevocation() async throws {
        try await TestApp.withApp(grantorAuthority: AuthoringJobTests.liveAuthority) { app, _ in
            let study = try await AuthoringJobTests.study(in: app)
            let studyID = try study.requireId()
            let service = app.grove[StudyService.self]
            let grants = app.grove[DelegationService.self]
            let owner = AuthoringJobTests.researcher("grantor")
            let (grant, delegated) = try await AuthoringJobTests.delegate(grants, studyID: studyID, owner: owner)
            let request = Self.input("Synthetic question")
            let first = try await AuthContext.$current.withValue(delegated) {
                try await service.createAuthoringJob(studyID: studyID, revision: study.draftRevision, input: request)
            }
            let repeated = try await AuthContext.$current.withValue(delegated) {
                try await service.createAuthoringJob(studyID: studyID, revision: study.draftRevision, input: request)
            }
            #expect(repeated.id == first.id)

            _ = try await AuthContext.$current.withValue(owner) { try await grants.revoke(studyID: studyID, delegationID: grant.id) }
            let audits = try await Self.auditTotal(app)
            let refusal = await #expect(throws: ServerError.self) {
                try await AuthContext.$current.withValue(delegated) {
                    try await service.createAuthoringJob(studyID: studyID, revision: study.draftRevision, input: request)
                }
            }
            #expect(refusal?.status == .forbidden)
            #expect(try await Self.auditTotal(app) == audits)
            #expect(try await AuthoringJobRecord.query(on: app.db).count() == 1)
        }
    }

    @Test
    func storageRejectsRevocationWithoutADelegationAndMovingAJobToAnother() async throws {
        try await TestApp.withApp(grantorAuthority: AuthoringJobTests.liveAuthority) { app, _ in
            let study = try await AuthoringJobTests.study(in: app)
            let owner = AuthoringJobTests.researcher("grantor")
            let grants = app.grove[DelegationService.self]
            let (grant, delegated) = try await AuthoringJobTests.delegate(grants, studyID: study.requireId(), owner: owner)
            let interactive = try await Self.record("Own", as: owner, study: study, in: app)
            interactive.erase(as: .revoked)
            interactive.revokedAt = Date()
            await #expect(throws: (any Error).self) { try await interactive.update(on: app.db) }

            let moved = try await Self.record("Own", as: owner, study: study, in: app)
            moved.delegationID = grant.id
            await #expect(throws: (any Error).self) { try await moved.update(on: app.db) }
            let detached = try await Self.record("Delegated", as: delegated, study: study, in: app)
            detached.delegationID = nil
            await #expect(throws: (any Error).self) { try await detached.update(on: app.db) }
        }
    }

    @Test
    func revocationDuringCandidateReviewDiscardsTheReview() async throws {
        let hook = DuringReview()
        let extractor = AuthoringExtractor { _, _ in .synthetic(try AuthoringJobTests.passages()) }
        let validator = FHIRValidationClient(expectedIdentity: QuestionnaireWorkerReply.identity, sendForPurpose: { purpose, bytes in
            try await hook.validation(purpose)
            return (200, try QuestionnaireWorkerReply.body(for: bytes, purpose: purpose))
        })
        try await TestApp.withApp(validator: validator, grantorAuthority: AuthoringJobTests.liveAuthority, authoringExtractor: extractor) { app, _ in
            let study = try await AuthoringJobTests.study(in: app)
            let studyID = try study.requireId()
            let proposal = try Self.timedProposal()
            let component = Component(
                studyId: studyID, data: .questionnaire(.init(questionnaire: "{}")), name: "Original", id: try proposal.componentId.requireId()
            )
            try await component.create(on: app.db)
            let service = app.grove[StudyService.self]
            let grants = app.grove[DelegationService.self]
            let owner = AuthoringJobTests.researcher("grantor")
            let (grant, delegated) = try await AuthoringJobTests.delegate(grants, studyID: studyID, owner: owner)
            await hook.install {
                _ = try await AuthContext.$current.withValue(owner) { try await grants.revoke(studyID: studyID, delegationID: grant.id) }
                await hook.recordAudits(try await Self.auditTotal(app))
            }
            let jobID = try await Self.create("Weekly", as: delegated, study: study, in: app)
            try await AuthContext.$current.withValue(delegated) {
                let extracted = try await service.extractAuthoringJob(studyID: studyID, id: jobID)
                #expect(extracted.status == .extracted)
                await #expect(throws: (any Error).self) {
                    try await service.createAuthoringCandidate(studyID: studyID, id: jobID, proposal: proposal)
                }
            }
            #expect(await hook.revoked)
            #expect(await hook.responseValidationsAfterRevocation == 0)
            #expect(try await Self.auditTotal(app) == (await hook.auditsAfterRevocation))
            let job = try #require(try await AuthoringJobRecord.find(jobID, on: app.db))
            #expect(job.status == .revoked && job.candidate == nil && job.passages == nil && job.attempt == nil)
        }
    }
}
