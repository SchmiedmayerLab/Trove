// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


struct AuthoringJobTests {
    private actor FirstValidationOutage {
        private var pending = true

        func consume() -> Bool {
            defer { pending = false }
            return pending
        }
    }

    private actor DuringExtraction {
        var action: (@Sendable () async throws -> Void)?

        func install(_ action: @escaping @Sendable () async throws -> Void) {
            self.action = action
        }

        func run() async throws {
            let operation = try #require(action)
            try await operation()
        }
    }

    static let liveAuthority = GrantorAuthorityProvider { actor in
        .init(issuer: actor.issuer, subject: actor.subject, enabled: true, roles: [])
    }

    /// The researchers of these tests administer the study's team.
    static let researchers = ["owner", "grantor", "another", "other", TeamFixtures.researcherSubject]

    static func study(in app: Application) async throws -> Study {
        let group = try await GroupFixtures.createGroup(on: app.db)
        for subject in researchers {
            try await TeamFixtures.grant(["/Test Group/admin"], on: app.db, to: subject)
        }
        return try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
    }

    static func researcher(_ subject: String) -> AuthContext {
        .init(
            issuer: TestApp.researcherIssuer,
            subject: subject,
            email: "researcher@example.test",
            roles: [],
            realm: .researcher,
            participantRole: TestApp.participantRole,
            executingClientID: "trove-cli",
            clientAccess: .interactive
        )
    }

    static func delegate(
        _ service: DelegationService, studyID: UUID, owner: AuthContext
    ) async throws -> (DelegationGrant, AuthContext) {
        let grant = try await AuthContext.$current.withValue(owner) {
            try await service.create(
                studyID: studyID,
                clientID: "trove-draft-editor",
                preset: .editStudyDraft,
                expiresAt: Date().addingTimeInterval(300)
            )
        }
        let delegated = AuthContext(
            issuer: owner.issuer,
            subject: owner.subject,
            email: "",
            roles: [],
            realm: .researcher,
            participantRole: TestApp.participantRole,
            executingClientID: "trove-draft-editor",
            clientAccess: .delegatedDraft,
            delegationID: grant.id
        )
        return (grant, delegated)
    }

    private static func source(_ text: String) -> Components.Schemas.AuthoringSourceInput {
        .init(requestId: UUID().uuidString, format: .text, sourceBase64: Data(text.utf8).base64EncodedString())
    }

    private static func verifyRetry(
        service: StudyService, study: Study, id: UUID, proposal: Components.Schemas.AuthoringCandidateInput, app: Application
    ) async throws {
        let studyID = try study.requireId()
        let unavailable = try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: proposal)
        let interrupted = try #require(unavailable.candidate)
        #expect(interrupted.validation == .unavailable || interrupted.evidence.contains { $0.status == .unavailable })
        var changed = proposal
        changed.instrument.name += " changed"
        let other = changed
        // A different proposal replaces the finished review. The original then replaces it again.
        let replaced = try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: other)
        #expect(replaced.candidate?.proposal.instrument.name == other.instrument.name)
        let result = try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: proposal)
        let candidate = try #require(result.candidate)
        #expect(candidate.validation == .valid)
        try await Self.verifyFailedReplacement(service: service, studyID: studyID, id: id, proposal: proposal, original: result)
        #expect(candidate.evidence.allSatisfy { $0.behaviorMatched })
        #expect(candidate.expiresAt > Date() && candidate.expiresAt <= Date().addingTimeInterval(3600))
        let resource = try #require(try JSONSerialization.jsonObject(with: Data(proposal.instrument.data.questionnaire.utf8)) as? [String: Any])
        let period = try #require(resource["effectivePeriod"] as? [String: String])
        let end = try #require(period["end"].flatMap(ISO8601DateFormatter().date(from:)))
        #expect(candidate.expiresAt == end)
        try await Self.verifyBlockedScenario(study: study, proposal: proposal, app: app)
        try await Self.verifyExpiry(jobID: id, study: study, candidate: candidate, app: app)
        #expect(candidate.evidence.map(\.status) == [.valid, .valid])
        #expect(candidate.evidence.map(\.responseDigest) == proposal.scenarios.map { FHIRValidationClient.digest(Data($0.response.utf8)) })
    }

    private static func verifyCandidate(_ proposal: Components.Schemas.AuthoringCandidateInput, in app: Application) async throws {
        let study = try await Self.study(in: app)
        let studyID = try study.requireId()
        let componentID = try proposal.componentId.requireId()
        let component = Component(studyId: studyID, data: .questionnaire(.init(questionnaire: "{}")), name: "Original", id: componentID)
        try await component.create(on: app.db)
        let service = app.grove[StudyService.self]
        @Sendable
        func apply(
            _ jobID: UUID, _ reviewSHA256: String, _ revision: UUID, _ input: Components.Schemas.QuestionnaireComponentInput
        ) async throws {
            _ = try await app.grove[ComponentService.self].replaceQuestionnaire(
                studyID: studyID,
                id: componentID,
                expectedRevision: revision,
                name: input.name,
                content: input.data,
                administrationLanguages: input.administrationLanguages,
                authoringReview: (jobID, reviewSHA256)
            )
        }
        try await AuthContext.$current.withValue(Self.researcher("owner")) {
            let job = try await service.createAuthoringJob(studyID: studyID, revision: study.draftRevision, input: Self.source("Synthetic"))
            let id = try job.id.requireId()
            _ = try await service.extractAuthoringJob(studyID: studyID, id: id)
            try await Self.verifyRetry(service: service, study: study, id: id, proposal: proposal, app: app)
            let reviewSHA256 = try await Self.verifyInterruptedReplacement(study: study, jobID: id, proposal: proposal, in: app)
            var altered = proposal.instrument
            altered.data = .init(questionnaire: proposal.instrument.data.questionnaire + " ")
            let mismatch = altered
            await #expect(throws: ServerError.self) { try await apply(id, reviewSHA256, study.draftRevision, mismatch) }
            var changedLanguages = proposal.instrument
            changedLanguages.administrationLanguages = ["de"]
            let languageMismatch = changedLanguages
            await #expect(throws: ServerError.self) { try await apply(id, reviewSHA256, study.draftRevision, languageMismatch) }
            await #expect(throws: ServerError.self) { try await apply(id, reviewSHA256, UUID(), proposal.instrument) }
            try await AuthContext.$current.withValue(Self.researcher("another")) {
                await #expect(throws: ServerError.self) { try await apply(id, reviewSHA256, study.draftRevision, proposal.instrument) }
            }
            try await Self.checkConcurrentApply { try await apply(id, reviewSHA256, study.draftRevision, proposal.instrument) }
            let stored = try #require(try await Component.find(componentID, on: app.db))
            #expect(stored.data == .questionnaire(proposal.instrument.data))
            #expect(stored.administration.languages == proposal.instrument.administrationLanguages)
            let applied = try await service.readAuthoringJob(studyID: studyID, id: id, cancel: false)
            let current = try #require(try await Study.find(studyID, on: app.db))
            #expect(applied.appliedRevision == current.draftRevision.uuidString)
            #expect(current.draftRevision != study.draftRevision)
            try await Self.checkApplyAudit(id: id, revision: current.draftRevision, in: app)
            try await Self.verifyQuota(study: current, appliedID: id, service: service, app: app)
            await #expect(throws: ServerError.self) { try await apply(id, reviewSHA256, current.draftRevision, proposal.instrument) }
        }
    }

    @Test(arguments: [false, true])
    func cancelOrRevokeWhileWorkerRunsPreventsResultCommit(revoke: Bool) async throws {
        let hook = DuringExtraction()
        let extractor = AuthoringExtractor { _, _ in
            try await hook.run()
            return .synthetic([.init(location: "line:1", text: "Synthetic result")])
        }
        let authority = GrantorAuthorityProvider { actor in
            .init(issuer: actor.issuer, subject: actor.subject, enabled: true, roles: [])
        }
        try await TestApp.withApp(grantorAuthority: authority, authoringExtractor: extractor) { app, _ in
            let study = try await Self.study(in: app)
            let studyID = try study.requireId()
            let service = app.grove[StudyService.self]
            let grants = app.grove[DelegationService.self]
            let owner = Self.researcher("grantor")
            let (grant, delegated) = try await Self.delegate(grants, studyID: studyID, owner: owner)
            try await AuthContext.$current.withValue(delegated) {
                let input = Self.source("Synthetic")
                let created = try await service.createAuthoringJob(studyID: studyID, revision: study.draftRevision, input: input)
                let jobID = try created.id.requireId()
                await hook.install {
                    if revoke {
                        _ = try await AuthContext.$current.withValue(owner) { try await grants.revoke(studyID: studyID, delegationID: grant.id) }
                    } else {
                        _ = try await service.readAuthoringJob(studyID: studyID, id: jobID, cancel: true)
                    }
                }
                await #expect(throws: ServerError.self) { try await service.extractAuthoringJob(studyID: studyID, id: jobID) }
                let retained = try #require(try await AuthoringJobRecord.find(jobID, on: app.db))
                #expect(retained.passages == nil)
                #expect(retained.status == (revoke ? .extracting : .cancelled))
                if revoke {
                    await #expect(throws: ServerError.self) { try await service.readAuthoringJob(studyID: studyID, id: jobID, cancel: false) }
                }
            }
        }
    }

    @Test(arguments: [FHIRValidationClient.Purpose.questionnaire, .questionnaireResponse])
    func bilingualCandidateAppliesOnceToItsReviewedRevision(unavailablePurpose: FHIRValidationClient.Purpose) async throws {
        let bytes = try Data(contentsOf: Self.fixtures.appending(path: "weekly.json"))
        var timed = try JSONDecoder().decode(Components.Schemas.AuthoringCandidateInput.self, from: bytes)
        var resource = try #require(try JSONSerialization.jsonObject(with: Data(timed.instrument.data.questionnaire.utf8)) as? [String: Any])
        resource["effectivePeriod"] = ["end": ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))]
        timed.instrument.data = .init(questionnaire: String(decoding: try JSONSerialization.data(withJSONObject: resource), as: UTF8.self))
        let proposal = timed
        let extractor = AuthoringExtractor { _, _ in
            .synthetic(try Self.passages())
        }
        let outage = FirstValidationOutage()
        let validator = FHIRValidationClient(expectedIdentity: QuestionnaireWorkerReply.identity, sendForPurpose: { purpose, bytes in
            if purpose == unavailablePurpose, await outage.consume() { throw FHIRValidationClient.unavailable }
            return (200, try QuestionnaireWorkerReply.body(for: bytes, purpose: purpose))
        })
        try await TestApp.withApp(validator: validator, grantorAuthority: Self.liveAuthority, authoringExtractor: extractor) { app, _ in
            try await Self.verifyCandidate(proposal, in: app)
        }
    }

    @Test
    func extractionRetryAndCancellationPreserveJobIdentityAndDraft() async throws {
        let extractor = AuthoringExtractor { bytes, format in
            #expect(format == .text)
            return .synthetic([.init(location: "line:1", text: String(decoding: bytes, as: UTF8.self))])
        }
        try await TestApp.withApp(grantorAuthority: Self.liveAuthority, authoringExtractor: extractor) { app, _ in
            let study = try await Self.study(in: app)
            let studyID = try study.requireId()
            let service = app.grove[StudyService.self]
            let source = Self.source("Synthetic question")
            try await AuthContext.$current.withValue(Self.researcher("owner")) {
                await #expect(throws: ServerError.self) {
                    try await service.createAuthoringJob(studyID: studyID, revision: UUID(), input: source)
                }
                let first = try await service.createAuthoringJob(studyID: studyID, revision: study.draftRevision, input: source)
                let retry = try await service.createAuthoringJob(studyID: studyID, revision: study.draftRevision, input: source)
                #expect(first == retry)
                let id = try first.id.requireId()
                var changed = source
                changed.sourceBase64 = Data("Different source".utf8).base64EncodedString()
                await #expect(throws: ServerError.self) {
                    try await service.createAuthoringJob(studyID: studyID, revision: study.draftRevision, input: changed)
                }
                let extracted = try await service.extractAuthoringJob(studyID: studyID, id: id)
                #expect(extracted.passages?.first?.text == "Synthetic question")
                #expect(extracted.status == .extracted)
                try await AuthContext.$current.withValue(Self.researcher("other")) {
                    await #expect(throws: ServerError.self) { try await service.readAuthoringJob(studyID: studyID, id: id, cancel: true) }
                    await #expect(throws: ServerError.self) { try await service.readAuthoringJob(studyID: studyID, id: id, cancel: false) }
                }
                let cancelled = try await service.readAuthoringJob(studyID: studyID, id: id, cancel: true)
                #expect(cancelled.status == .cancelled)
                #expect(cancelled.passages == nil)
                let persisted = try #require(try await AuthoringJobRecord.find(id, on: app.db))
                #expect(persisted.source == nil)
                #expect(persisted.passages == nil)
                await #expect(throws: ServerError.self) { try await service.extractAuthoringJob(studyID: studyID, id: id) }
                let unchanged = try #require(try await Study.find(studyID, on: app.db))
                #expect(unchanged.draftRevision == study.draftRevision)
            }
        }
    }
}


extension AuthoringJobTests {
    private static func verifyInterruptedReplacement(
        study: Study, jobID: UUID, proposal: Components.Schemas.AuthoringCandidateInput, in app: Application
    ) async throws -> String {
        let reviewSHA256 = try await Self.verifyReplacement(study: study, jobID: jobID, proposal: proposal, in: app)
        let studyID = try study.requireId()
        let service = app.grove[StudyService.self]
        let job = try #require(try await AuthoringJobRecord.find(jobID, on: app.db))
        let candidate = try #require(try job.reviewedCandidate())
        let attempt = UUID()
        job.attempt = attempt
        job.leaseUntil = Date().addingTimeInterval(180)
        try await job.update(on: app.db)
        await #expect(throws: ServerError.self) {
            try await service.createAuthoringCandidate(studyID: studyID, id: jobID, proposal: candidate.proposal)
        }
        #expect(try await AuthoringJobRecord.find(jobID, on: app.db)?.attempt == attempt)

        job.leaseUntil = Date().addingTimeInterval(-1)
        try await job.update(on: app.db)
        let recovered = try await service.createAuthoringCandidate(studyID: studyID, id: jobID, proposal: candidate.proposal)
        #expect(recovered.reviewSHA256 == reviewSHA256)
        #expect(recovered.candidate == candidate)
        let stored = try #require(try await AuthoringJobRecord.find(jobID, on: app.db))
        #expect(stored.attempt == nil)
        #expect(stored.leaseUntil == nil)
        return reviewSHA256
    }

    private static func verifyFailedReplacement(
        service: StudyService,
        studyID: UUID,
        id: UUID,
        proposal: Components.Schemas.AuthoringCandidateInput,
        original: Components.Schemas.AuthoringJob
    ) async throws {
        var malformed = proposal
        malformed.scenarios[0].response = "{"
        let invalid = malformed
        await #expect(throws: ServerError.self) {
            try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: invalid)
        }
        let retained = try await service.readAuthoringJob(studyID: studyID, id: id, cancel: false)
        #expect(retained.reviewSHA256 == original.reviewSHA256)
        #expect(retained.candidate == original.candidate)
    }
}


extension DocumentExtraction {
    static var syntheticIdentity: String { "sha256:" + String(repeating: "a", count: 64) }

    static func synthetic(_ passages: [Components.Schemas.AuthoringPassage]) -> Self {
        .extracted(passages, identity: syntheticIdentity)
    }
}


extension AuthoringJobTests {
    /// A study editor's job keeps its owner: after the grant ends, the owner no longer extracts it but still cancels it.
    @Test
    func theOwnerCancelsAJobAfterLosingEditAccess() async throws {
        try await TestApp.withApp(grantorAuthority: Self.liveAuthority) { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
            let studyID = try study.requireId()
            try await TeamFixtures.grant(["/Test Group/researcher", "/Test Group/study-editor"], on: app.db, to: "editor")
            let service = app.grove[StudyService.self]
            try await AuthContext.$current.withValue(Self.researcher("editor")) {
                let job = try await service.createAuthoringJob(studyID: studyID, revision: study.draftRevision, input: Self.source("Question"))
                let id = try job.id.requireId()
                try await TeamFixtures.synchronize(subject: "editor", paths: ["/Test Group/researcher"], on: app.db)
                await #expect(throws: ServerError.self) { try await service.extractAuthoringJob(studyID: studyID, id: id) }
                let cancelled = try await service.readAuthoringJob(studyID: studyID, id: id, cancel: true)
                #expect(cancelled.status == .cancelled)
            }
            let sql = try #require(app.db as? any SQLDatabase)
            let actions = try await sql.raw("SELECT action FROM audit_events WHERE action LIKE 'authoring.job.%' ORDER BY occurred_at, id")
                .all(decodingColumn: "action", as: String.self)
            #expect(actions.last == "authoring.job.cancelled")
        }
    }
}
