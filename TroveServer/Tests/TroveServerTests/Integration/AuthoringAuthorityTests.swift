// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


extension AuthoringJobTests {
    private actor StudyMembership {
        private var team: (database: any Database, id: UUID)?
        private(set) var extractions = 0

        func track(_ study: Study, on database: any Database) {
            team = (database, study.$group.id)
        }

        /// Ends the owner's membership in the study's team.
        func removeStudyGroup() async throws {
            let team = try #require(team)
            try await TeamFixtures.removeMembership(from: team.id, on: team.database, of: "owner")
        }

        func extracted() {
            extractions += 1
        }

        func fetch(_ actor: AuditActor) -> GrantorAuthority {
            .init(issuer: actor.issuer, subject: actor.subject, enabled: true, roles: [])
        }
    }

    private static let syntheticSource = "eA=="

    private static func startJob(study: Study, on service: StudyService) async throws -> UUID {
        let input = Components.Schemas.AuthoringSourceInput(requestId: UUID().uuidString, format: .text, sourceBase64: syntheticSource)
        let job = try await service.createAuthoringJob(studyID: study.requireId(), revision: study.draftRevision, input: input)
        return try job.id.requireId()
    }

    private static func addReviewTarget(studyID: UUID, on app: Application) async throws -> Components.Schemas.AuthoringCandidateInput {
        let proposal = try weeklyProposal()
        let component = Component(
            studyId: studyID, data: .questionnaire(.init(questionnaire: "{}")), name: "Target", id: try proposal.componentId.requireId()
        )
        try await component.create(on: app.db)
        return proposal
    }

    private static func setDisclosureFailure(_ enabled: Bool, sql: any SQLDatabase, postgres: Bool) async throws {
        if !enabled {
            if postgres {
                try await sql.raw("DROP TRIGGER reject_authoring_disclosure ON audit_events").run()
            } else {
                try await sql.raw("DROP TRIGGER reject_authoring_disclosure").run()
            }
        } else if postgres {
            try await sql.raw("""
                CREATE TRIGGER reject_authoring_disclosure BEFORE INSERT ON audit_events FOR EACH ROW
                WHEN (NEW.action = 'authoring.job.disclosure') EXECUTE FUNCTION trove_reject_audit_mutation()
                """)
                .run()
        } else {
            try await sql.raw("""
                CREATE TRIGGER reject_authoring_disclosure BEFORE INSERT ON audit_events WHEN NEW.action = 'authoring.job.disclosure'
                BEGIN SELECT RAISE(ABORT, 'Synthetic audit failure'); END
                """)
                .run()
        }
    }

    private static func expectForbiddenApply(
        _ update: ReviewedAuthoringUpdate, studyID: UUID, revision: UUID, on service: StudyService
    ) async throws {
        do {
            try await service.editDraft(id: studyID, expectedRevision: revision, candidate: update) { _, _ in
                Issue.record("Removed member reached the draft edit")
            }
            Issue.record("The stale member's reviewed apply succeeded")
        } catch let error as ServerError {
            #expect(error.status == .forbidden)
        }
    }

    private static func verifyDisclosure(
        id: UUID, studyID: UUID, revision: UUID, proposal: Components.Schemas.AuthoringCandidateInput, on app: Application
    ) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let service = app.grove[StudyService.self]
        let disclosures: SQLQueryString = """
            SELECT target_version FROM audit_events WHERE target_id = \(bind: id) AND action = 'authoring.job.disclosure'
            """
        let mutations: SQLQueryString = """
            SELECT id FROM audit_events WHERE target_id = \(bind: id) AND action = 'authoring.job.candidate'
            """
        let postgres = Environment.get("TROVE_TEST_POSTGRES_PORT") != nil
        let before = try await sql.raw(disclosures).all().count
        try await Self.setDisclosureFailure(true, sql: sql, postgres: postgres)
        await #expect(throws: (any Error).self) {
            try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: proposal)
        }
        let rolledBack = try #require(try await AuthoringJobRecord.find(id, on: app.db))
        #expect(rolledBack.candidate == nil && rolledBack.attempt == nil)
        #expect(try await sql.raw(disclosures).all().count == before)

        try await Self.setDisclosureFailure(false, sql: sql, postgres: postgres)
        let reviewed = try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: proposal)
        #expect(reviewed.candidate?.validation == .valid && reviewed.passages?.isEmpty == false)
        #expect(try await sql.raw(disclosures).all().count == before + 1)
        let written = try await sql.raw(mutations).all().count
        let stored = try #require(try await AuthoringJobRecord.find(id, on: app.db)?.candidate)
        try await Self.setDisclosureFailure(true, sql: sql, postgres: postgres)
        await #expect(throws: (any Error).self) {
            try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: proposal)
        }
        #expect(try await AuthoringJobRecord.find(id, on: app.db)?.candidate == stored)
        #expect(try await sql.raw(disclosures).all().count == before + 1)
        try await Self.setDisclosureFailure(false, sql: sql, postgres: postgres)
        let replay = try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: proposal)
        #expect(replay == reviewed)
        #expect(try await AuthoringJobRecord.find(id, on: app.db)?.candidate == stored)
        #expect(try await sql.raw(mutations).all().count == written)
        #expect(try await sql.raw(disclosures).all().count == before + 2)

        try await service.editDraft(id: studyID, expectedRevision: revision) { _, _ in }
        #expect(try await service.readAuthoringJob(studyID: studyID, id: id, cancel: false) == reviewed)
        let rows = try await sql.raw(disclosures).all()
        #expect(rows.count == before + 3)
        let digest = try #require(reviewed.reviewSHA256)
        let reviewVersion = "\(revision.uuidString)/\(digest)"
        let versions = try rows.map { try $0.decode(column: "target_version", as: String.self) }
        #expect(versions.filter { $0 == revision.uuidString }.count == before)
        #expect(versions.filter { $0 == reviewVersion }.count == 3)
    }

    @Test
    func staleInteractiveMembershipCannotStartOrDiscloseOrApply() async throws {
        let membership = StudyMembership()
        let extractor = AuthoringExtractor { _, _ in
            await membership.extracted()
            return .synthetic(try Self.passages())
        }
        try await TestApp.withApp(
            validator: QuestionnaireWorkerReply.validator(), grantorAuthority: .init { await membership.fetch($0) }, authoringExtractor: extractor
        ) { app, _ in
            let study = try await Self.study(in: app)
            await membership.track(study, on: app.db)
            let studyID = try study.requireId()
            let proposal = try await Self.addReviewTarget(studyID: studyID, on: app)
            let service = app.grove[StudyService.self]
            try await AuthContext.$current.withValue(Self.researcher("owner")) {
                let queued = try await Self.startJob(study: study, on: service)
                let reviewed = try await Self.startJob(study: study, on: service)
                _ = try await service.extractAuthoringJob(studyID: studyID, id: reviewed)
                let result = try await service.createAuthoringCandidate(studyID: studyID, id: reviewed, proposal: proposal)
                let reviewSHA256 = try #require(result.reviewSHA256)
                let sql = try #require(app.db as? any SQLDatabase)
                let audits = try await sql.raw("SELECT id FROM audit_events").all().count
                try await membership.removeStudyGroup()

                await #expect(throws: ServerError.self) { try await Self.startJob(study: study, on: service) }
                await #expect(throws: ServerError.self) { try await service.extractAuthoringJob(studyID: studyID, id: queued) }
                await #expect(throws: ServerError.self) { try await service.readAuthoringJob(studyID: studyID, id: reviewed, cancel: false) }
                await #expect(throws: ServerError.self) {
                    try await service.createAuthoringCandidate(studyID: studyID, id: reviewed, proposal: proposal)
                }
                let update = ReviewedAuthoringUpdate(
                    jobID: reviewed, sha256: reviewSHA256, componentID: try proposal.componentId.requireId(), instrument: proposal.instrument
                )
                try await Self.expectForbiddenApply(update, studyID: studyID, revision: study.draftRevision, on: service)
                #expect(await membership.extractions == 1)
                #expect(try await sql.raw("SELECT id FROM audit_events").all().count == audits)
                #expect(try await AuthoringJobRecord.query(on: app.db).count() == 2)
                #expect(try await AuthoringJobRecord.find(queued, on: app.db)?.status == .queued)
                #expect(try await AuthoringJobRecord.find(reviewed, on: app.db)?.appliedRevision == nil)
                #expect(try await Study.find(studyID, on: app.db)?.draftRevision == study.draftRevision)
            }
        }
    }

    @Test
    func interactiveGroupRemovalDuringExtractionPreventsResultCommit() async throws {
        let membership = StudyMembership()
        let extractor = AuthoringExtractor { _, _ in
            await membership.extracted()
            try await membership.removeStudyGroup()
            return .synthetic(try Self.passages())
        }
        try await TestApp.withApp(grantorAuthority: .init { await membership.fetch($0) }, authoringExtractor: extractor) { app, _ in
            let study = try await Self.study(in: app)
            await membership.track(study, on: app.db)
            let studyID = try study.requireId()
            let service = app.grove[StudyService.self]
            try await AuthContext.$current.withValue(Self.researcher("owner")) {
                let id = try await Self.startJob(study: study, on: service)
                await #expect(throws: ServerError.self) { try await service.extractAuthoringJob(studyID: studyID, id: id) }
                let row = try #require(try await AuthoringJobRecord.find(id, on: app.db))
                #expect(await membership.extractions == 1)
                #expect(row.status == .extracting && row.passages == nil)
                let sql = try #require(app.db as? any SQLDatabase)
                #expect(try await sql.raw("""
                    SELECT id FROM audit_events WHERE target_id = \(bind: id)
                        AND action IN ('authoring.job.completed', 'authoring.job.disclosure')
                    """)
                    .all()
                    .isEmpty)
            }
        }
    }

    @Test
    func freshReviewNeedsCommittedDisclosureAndExactRetryKeepsTheEvidence() async throws {
        let extractor = AuthoringExtractor { _, _ in .synthetic(try Self.passages()) }
        try await TestApp.withApp(
            validator: QuestionnaireWorkerReply.validator(), grantorAuthority: Self.liveAuthority, authoringExtractor: extractor
        ) { app, _ in
            let study = try await Self.study(in: app)
            let studyID = try study.requireId()
            let proposal = try await Self.addReviewTarget(studyID: studyID, on: app)
            let service = app.grove[StudyService.self]
            try await AuthContext.$current.withValue(Self.researcher("owner")) {
                let id = try await Self.startJob(study: study, on: service)
                _ = try await service.extractAuthoringJob(studyID: studyID, id: id)
                try await Self.verifyDisclosure(id: id, studyID: studyID, revision: study.draftRevision, proposal: proposal, on: app)
            }
        }
    }

    @Test
    func reviewedApplyPassesDevelopmentCORSPreflight() async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            configureDevelopmentCORS(for: app, enabled: true)
            let origin = "http://localhost:3000"
            let headers = ["if-match", "trove-authoring-job-id", "trove-authoring-review-sha256"]
            let path = "\(apiBasePath)/studies/\(UUID())/components/questionnaire/\(UUID())"
            let preflight = try await app.sendRequest(.OPTIONS, path) { request in
                request.headers.add(name: "Origin", value: origin)
                request.headers.add(name: "Access-Control-Request-Method", value: "PUT")
                request.headers.add(name: "Access-Control-Request-Headers", value: headers.joined(separator: ", "))
            }
            #expect(preflight.status == .ok)
            #expect(preflight.headers.first(name: "Access-Control-Allow-Origin") == origin)
            let allowed = preflight.headers.first(name: "Access-Control-Allow-Headers") ?? ""
            let names = Set(allowed.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            #expect(names.isSuperset(of: headers))
        }
    }
}
