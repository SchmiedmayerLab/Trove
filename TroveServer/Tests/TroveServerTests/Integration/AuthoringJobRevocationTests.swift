// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


struct AuthoringJobRevocationTests {
    enum Step: CaseIterable, Sendable {
        /// The grant is revoked while the job is queued; its next step runs the extractor.
        case extraction
        /// The grant is revoked after extraction; its next step validates a candidate.
        case candidateReview
    }

    private actor Calls {
        private(set) var extractions = 0
        private(set) var validations = 0

        func extracted() {
            extractions += 1
        }

        func validated() {
            validations += 1
        }
    }

    private static func source() -> Components.Schemas.AuthoringSourceInput {
        .init(requestId: UUID().uuidString, format: .text, sourceBase64: Data("Synthetic question".utf8).base64EncodedString())
    }

    private static func auditCount(_ app: Application) async throws -> Int {
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM audit_events").first())
        return try row.decode(column: "count", as: Int.self)
    }

    private static func attempt(_ step: Step, service: StudyService, studyID: UUID, jobID: UUID) async throws {
        switch step {
        case .extraction:
            _ = try await service.extractAuthoringJob(studyID: studyID, id: jobID)
        case .candidateReview:
            _ = try await service.createAuthoringCandidate(studyID: studyID, id: jobID, proposal: AuthoringJobTests.weeklyProposal())
        }
    }

    /// Work that does not run under the grant continues.
    private static func verifyUnaffected(_ jobID: UUID, studyID: UUID, owner: AuthContext, in app: Application) async throws {
        let unaffected = try #require(try await AuthoringJobRecord.find(jobID, on: app.db))
        #expect(unaffected.status == .queued && unaffected.delegationID == nil && unaffected.source != nil)
        let extracted = try await AuthContext.$current.withValue(owner) {
            try await app.grove[StudyService.self].extractAuthoringJob(studyID: studyID, id: jobID)
        }
        #expect(extracted.status == .extracted)
    }

    @Test(arguments: Step.allCases)
    func revocationEndsDelegatedJobsBeforeTheirNextStep(step: Step) async throws {
        let calls = Calls()
        let extractor = AuthoringExtractor { bytes, _ in
            await calls.extracted()
            return .synthetic([.init(location: "line:1", text: String(decoding: bytes, as: UTF8.self))])
        }
        let validator = FHIRValidationClient(expectedIdentity: QuestionnaireWorkerReply.identity, sendForPurpose: { purpose, bytes in
            await calls.validated()
            return (200, try QuestionnaireWorkerReply.body(for: bytes, purpose: purpose))
        })
        try await TestApp.withApp(validator: validator, grantorAuthority: AuthoringJobTests.liveAuthority, authoringExtractor: extractor) { app, _ in
            let study = try await AuthoringJobTests.study(in: app)
            let studyID = try study.requireId()
            let service = app.grove[StudyService.self]
            let grants = app.grove[DelegationService.self]
            let owner = AuthoringJobTests.researcher("grantor")
            let (grant, delegated) = try await AuthoringJobTests.delegate(grants, studyID: studyID, owner: owner)
            let interactive = try await AuthContext.$current.withValue(owner) {
                try await service.createAuthoringJob(studyID: studyID, revision: study.draftRevision, input: Self.source()).id.requireId()
            }
            let jobID = try await AuthContext.$current.withValue(delegated) {
                let job = try await service.createAuthoringJob(studyID: studyID, revision: study.draftRevision, input: Self.source())
                let jobID = try job.id.requireId()
                if step == .candidateReview {
                    #expect(try await service.extractAuthoringJob(studyID: studyID, id: jobID).status == .extracted)
                }
                return jobID
            }
            _ = try await AuthContext.$current.withValue(owner) { try await grants.revoke(studyID: studyID, delegationID: grant.id) }
            let audits = try await Self.auditCount(app)
            let extractions = await calls.extractions

            try await AuthContext.$current.withValue(delegated) {
                await #expect(throws: ServerError.self) { try await Self.attempt(step, service: service, studyID: studyID, jobID: jobID) }
                await #expect(throws: ServerError.self) { try await service.readAuthoringJob(studyID: studyID, id: jobID, cancel: false) }
            }
            #expect(await calls.extractions == extractions)
            #expect(await calls.validations == 0)
            #expect(try await Self.auditCount(app) == audits)
            let revoked = try #require(try await AuthoringJobRecord.find(jobID, on: app.db))
            #expect(revoked.status == .revoked)
            #expect(revoked.delegationID == grant.id)
            #expect(revoked.source == nil && revoked.passages == nil && revoked.candidate == nil)
            #expect(revoked.attempt == nil && revoked.leaseUntil == nil)
            try await Self.verifyUnaffected(interactive, studyID: studyID, owner: owner, in: app)
        }
    }
}


extension AuthoringJobRevocationTests {
    private static let membership = GrantorAuthorityProvider { actor in
        let groups = switch actor.subject {
        case "grantor": ["/Test Group/admin"]
        case "colleague": ["/Test Group/researcher"]
        default: ["/Other Group/admin"]
        }
        return .init(issuer: actor.issuer, subject: actor.subject, enabled: true, roles: [TestApp.researcherRole], groups: groups)
    }

    private static func member(_ subject: String, group: String) -> AuthContext {
        .init(
            issuer: TestApp.issuer,
            subject: subject,
            email: "\(subject)@example.test",
            roles: [TestApp.researcherRole],
            groups: [group],
            researcherRole: TestApp.researcherRole,
            participantRole: TestApp.participantRole,
            executingClientID: "trove-cli",
            clientAccess: .interactive
        )
    }

    @Test
    func revokedOutcomeIsReadableOnlyByInteractiveResearchersOfTheStudy() async throws {
        #expect(KeycloakClientPolicy.draftPermission(for: Operations.GetAuthoringJobRevocation.id) == nil)
        try await TestApp.withApp(grantorAuthority: Self.membership) { app, _ in
            let study = try await AuthoringJobTests.study(in: app)
            let studyID = try study.requireId()
            let service = app.grove[StudyService.self]
            let grants = app.grove[DelegationService.self]
            let owner = Self.member("grantor", group: "/Test Group/admin")
            let (grant, delegated) = try await AuthoringJobTests.delegate(grants, studyID: studyID, owner: owner)
            let jobID = try await AuthContext.$current.withValue(delegated) {
                try await service.createAuthoringJob(studyID: studyID, revision: study.draftRevision, input: Self.source()).id.requireId()
            }
            let revoked = try await AuthContext.$current.withValue(owner) { try await grants.revoke(studyID: studyID, delegationID: grant.id) }
            let revokedAt = try #require(revoked.revokedAt)

            for reader in [owner, Self.member("colleague", group: "/Test Group/researcher")] {
                let outcome = try await AuthContext.$current.withValue(reader) {
                    try await service.readAuthoringJobRevocation(studyID: studyID, id: jobID)
                }
                #expect(outcome.id == jobID.uuidString && outcome.status == .revoked)
                #expect(outcome.delegationId == grant.id.uuidString)
                #expect(abs(outcome.revokedAt.timeIntervalSince(revokedAt)) < 0.001)
                let fields = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(outcome)) as? [String: Any])
                #expect(Set(fields.keys) == ["id", "status", "delegationId", "revokedAt"])
            }
            for denied in [delegated, Self.member("outsider", group: "/Other Group/admin")] {
                await #expect(throws: ServerError.self) {
                    try await AuthContext.$current.withValue(denied) { try await service.readAuthoringJobRevocation(studyID: studyID, id: jobID) }
                }
            }
            // Only revoked jobs have an outcome to read; the full job stays unreadable to the grantor.
            await #expect(throws: ServerError.self) {
                try await AuthContext.$current.withValue(owner) { try await service.readAuthoringJob(studyID: studyID, id: jobID, cancel: false) }
            }
        }
    }
}
