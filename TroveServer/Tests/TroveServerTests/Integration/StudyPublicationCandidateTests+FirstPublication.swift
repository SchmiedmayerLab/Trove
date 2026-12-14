//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


extension StudyPublicationCandidateTests {
    @Test
    func firstPublicationRejectsValidatorIdentityChange() async throws {
        let storage = PublicationStorage()
        let replacement = FHIRValidationClient(
            expectedIdentity: "sha256:" + String(repeating: "b", count: 64),
            sendForPurpose: { _, _ in
                Issue.record("First publication must use the prepared evidence without calling the replacement validator")
                return (503, Data())
            }
        )
        try await PublicationWorkflowFixtures.withApp(
            storageProvider: storage, validator: QuestionnaireWorkerReply.validator()
        ) { app, token in
            let study = try await Self.study(on: app)
            let report = try await Self.validate(study, app: app, token: token)
            let candidate = try await Self.storedCandidate(report, app: app)
            try candidate.requireCurrentEvidence(validatorIdentity: QuestionnaireWorkerReply.identity, now: Date())
            try #require(candidate.validatorIdentity != replacement.expectedIdentity)
            try await TestDatabase.withRestartedApplication(app) { reopened in
                try await configureServices(
                    for: reopened,
                    storageProvider: storage,
                    validator: replacement,
                    sourceKeyring: TestApp.sourceKeyring(),
                    grantorAuthority: Self.authority
                )
                _ = try await TestApp.configureTransport(for: reopened)
                try await Self.expectRefusedPublication(
                    candidate,
                    app: reopened,
                    token: token,
                    storage: storage,
                    detail: "Validation is no longer current; validate the study draft again"
                )
            }
        }
    }

    @Test
    func firstPublicationRejectsExpiredCandidateWithUnexpiredArchive() async throws {
        let storage = PublicationStorage()
        try await PublicationWorkflowFixtures.withApp(
            storageProvider: storage, validator: QuestionnaireWorkerReply.validator()
        ) { app, token in
            let study = try await Self.study(on: app)
            // Insert historical evidence through the real candidate schema, with a freshly staged, still usable archive.
            let candidate = try await Self.stageCandidate(study, on: app, createdAt: Date().addingTimeInterval(-7200))
            try candidate.requireCurrentEvidence(validatorIdentity: QuestionnaireWorkerReply.identity, now: candidate.createdAt)
            try #require(candidate.expiresAt < Date())
            try await Self.expectRefusedPublication(
                candidate,
                app: app,
                token: token,
                storage: storage,
                detail: "Validation is no longer current; validate the study draft again"
            )
        }
    }

    @Test
    func competingPreparedFirstPublicationsRetainOnlyWinningBytes() async throws {
        let registration = try ProviderFixture.registration()
        let storage = PublicationStorage()
        let beforeAcceptance = Mutex<(@Sendable () async throws -> Void)?>(nil)
        let authority = GrantorAuthorityProvider { actor in
            let action = beforeAcceptance.withLock { pending in
                defer { pending = nil }
                return pending
            }
            try await action?()
            return try await Self.authority.fetch(actor)
        }
        try await PublicationRouteLossTests.withApp(
            registration: registration,
            storageProvider: storage,
            grantorAuthority: authority
        ) { app, token in
            let candidates = try await Self.prepareCompetingCandidates(registration, app: app, token: token)
            let study = candidates.study
            let losing = candidates.losing
            let winning = candidates.winning
            let winnerID = try winning.requireId()
            let loserID = try losing.requireId()
            try #require(winnerID != loserID && winning.artifactID != losing.artifactID)
            try #require(winning.publicationRevision == 1 && losing.publicationRevision == 1)
            try #require(winning.draftRevision == study.draftRevision && losing.draftRevision == study.draftRevision)
            try #require(try await PublishedStudy.query(on: app.db).count() == 0)
            let losingBytes = try await storage.download(key: losing.artifact.key)
            let winningBytes = try await storage.download(key: winning.artifact.key)
            try #require(losingBytes != winningBytes && FHIRValidationClient.digest(losingBytes) == losing.bundleDigest)
            try #require(FHIRValidationClient.digest(winningBytes) == winning.bundleDigest)
            let auditCount = try await TaskCompletionFixture.count("audit_events", on: app)

            // The first request has reached publication authority, but has yet to lock the study.
            // Commit its competitor at that boundary, then let the first attempt proceed.
            beforeAcceptance.withLock { pending in
                pending = {
                    let response = try await Self.publish(study, validationID: winnerID.uuidString, app: app, token: token)
                    try #require(response.status == .created)
                    let accepted = try response.content.decode(Components.Schemas.PublishedStudyResponse.self)
                    #expect(UUID(uuidString: accepted.id) == winnerID)
                }
            }
            let response = try await Self.publish(study, validationID: loserID.uuidString, app: app, token: token)
            try #require(response.status == .conflict)
            let problem = try JSONDecoder().decode(Components.Schemas.ProblemDetails.self, from: Data(buffer: response.body))
            #expect(problem.detail == "A publication was accepted after validation; validate the draft again")

            try await Self.expectWinningPublication(winning, bytes: winningBytes, storage: storage, app: app)
            let artifacts = try await StoredArtifact.query(on: app.db).all()
            #expect(artifacts.filter { $0.state == .retained }.map(\.id) == [winning.artifactID])
            #expect(artifacts.filter { $0.state == .ready }.map(\.id) == [losing.artifactID])
            #expect(await storage.uploads == [losing.artifact.key, winning.artifact.key])
            #expect(try await TaskCompletionFixture.count("audit_events", on: app) == auditCount + 1)
        }
    }
}


extension StudyPublicationCandidateTests {
    private struct CompetingCandidates {
        let study: Study
        let losing: StudyPublicationCandidate
        let winning: StudyPublicationCandidate
    }

    private static func prepareCompetingCandidates(
        _ registration: ProviderRegistration, app: Application, token: String?
    ) async throws -> CompetingCandidates {
        let draft = try await Self.study(on: app)
        let studyID = try draft.requireId()
        let optionalRoute = PublicationRouteLossTests.providerRequirement(registration, .optional)
        let revision = try await PublicationReadinessTests.patchRequirements(
            studyID, revision: draft.draftRevision, [optionalRoute], app: app, token: token
        )
        let study = try #require(try await Study.find(studyID, on: app.db))
        try #require(study.draftRevision == revision)

        // Approval can change independently of the draft. Both candidates are eligible once the route is available:
        // the first grants no route, and the second grants the now approved route.
        try await PublicationRouteLossTests.setApproval(false, for: registration, on: app)
        let first = try await Self.validate(study, app: app, token: token)
        let losing = try await Self.storedCandidate(first, app: app)
        try #require(losing.snapshot.collectionPolicy.unavailableRequirements.count == 1)
        try #require(losing.snapshot.collectionPolicy.requirements.isEmpty)

        try await PublicationRouteLossTests.setApproval(true, for: registration, on: app)
        let second = try await Self.validate(study, app: app, token: token)
        let winning = try await Self.storedCandidate(second, app: app)
        try #require(winning.snapshot.collectionPolicy.unavailableRequirements.isEmpty)
        try #require(winning.snapshot.collectionPolicy.requirements.count == 1)
        return .init(study: study, losing: losing, winning: winning)
    }

    private static func expectWinningPublication(
        _ winner: StudyPublicationCandidate, bytes: Data, storage: PublicationStorage, app: Application
    ) async throws {
        let publications = try await PublishedStudy.query(on: app.db).all()
        try #require(publications.count == 1)
        let published = try #require(publications.first)
        #expect(published.id == winner.id && published.revision == 1)
        #expect(published.artifactID == winner.artifactID && published.bundleDigest == winner.bundleDigest)
        #expect(published.bundleKey == winner.artifact.key)
        let reads = await storage.downloads
        #expect(try await app.grove[PublishedStudyService.self].publicationBytes(published) == bytes)
        #expect(await storage.downloads == reads + [winner.artifact.key])
    }

    static func storedCandidate(_ report: Components.Schemas.StudyPublicationCandidate, app: Application) async throws -> StudyPublicationCandidate {
        let id = try #require(UUID(uuidString: report.id))
        return try #require(try await StudyPublicationCandidate.find(id, on: app.db))
    }

    static func expectRefusedPublication(
        _ candidate: StudyPublicationCandidate, app: Application, token: String?, storage: PublicationStorage, detail: String
    ) async throws {
        let study = try #require(try await Study.find(candidate.studyID, on: app.db))
        let before = try #require(try await StoredArtifact.find(candidate.artifactID, on: app.db))
        try #require(before.state == .ready && before.expiresAt > Date())
        try #require(candidate.draftRevision == study.draftRevision)
        let artifactCount = try await StoredArtifact.query(on: app.db).count()
        let candidateCount = try await StudyPublicationCandidate.query(on: app.db).count()
        let sql = try #require(app.db as? any SQLDatabase)
        let lifecycles = sql.raw("SELECT study_id FROM \(ident: StudyLifecycle.schema)")
        let lifecycleCount = try await lifecycles.all().count
        let auditCount = try await TaskCompletionFixture.count("audit_events", on: app)
        let storageBefore = await storage.snapshot()
        try #require(storageBefore.keys.contains(candidate.artifact.key))
        let response = try await Self.publish(study, validationID: candidate.requireId().uuidString, app: app, token: token)
        #expect(await storage.snapshot() == storageBefore)
        try #require(response.status == .conflict)
        let problem = try JSONDecoder().decode(Components.Schemas.ProblemDetails.self, from: Data(buffer: response.body))
        #expect(problem.detail == detail)
        #expect(try await PublishedStudy.query(on: app.db).count() == 0)
        #expect(try await StoredArtifact.query(on: app.db).count() == artifactCount)
        #expect(try await StoredArtifact.query(on: app.db).filter(\.$state == .retained).count() == 0)
        #expect(try await StudyPublicationCandidate.query(on: app.db).count() == candidateCount)
        let after = try #require(try await StoredArtifact.find(candidate.artifactID, on: app.db))
        #expect(after.state == .ready && after.cleanupAfter == before.cleanupAfter)
        #expect(try await lifecycles.all().count == lifecycleCount)
        #expect(try await TaskCompletionFixture.count("audit_events", on: app) == auditCount)
    }
}
