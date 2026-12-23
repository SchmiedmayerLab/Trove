// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import OpenAPIRuntime
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


struct StudyExportDisclosureAuthorityTests {
    enum AuthorityLoss: CaseIterable, Sendable {
        /// The researcher keeps the administrator role and `data-reader`, which inspects data but does not export it.
        case exportGrants
        /// The researcher keeps only the administrator role.
        case studyGrants
        case providerUnavailable

        var status: HTTPStatus {
            self == .providerUnavailable ? .serviceUnavailable : .forbidden
        }
    }

    private actor Authority {
        private var loss: AuthorityLoss?

        static func apply(_ loss: AuthorityLoss, on database: any Database) async throws {
            let paths = switch loss {
            case .exportGrants: ["/Test Group/admin", "/Test Group/data-reader"]
            case .studyGrants: ["/Test Group/admin"]
            case .providerUnavailable: PublicationWorkflowFixtures.researcherPaths
            }
            try await TeamFixtures.synchronize(subject: TeamFixtures.researcherSubject, paths: paths, on: database)
        }

        func revoke(_ loss: AuthorityLoss) {
            self.loss = loss
        }

        /// A lost grant is revoked in the database, as a team administrator would; an unavailable provider fails the read.
        func fetch(_ actor: AuditActor) async throws -> GrantorAuthority {
            if loss == .providerUnavailable {
                return try await GrantorAuthorityProvider.unavailable.fetch(actor)
            }
            return .init(issuer: actor.issuer, subject: actor.subject, enabled: true)
        }
    }

    private enum SegmentScenario: CaseIterable, Sendable {
        case authorityLossInEmptyExport
        case authorityUnavailableInClinicalExport
        case clinicalOwnerWithdraws
        case taskOwnerWithdraws
        case omissionOwnerWithdraws
    }

    private enum OwnerCapture: Sendable {
        case unrestricted
        case explicitWithoutMembers
        case omittedLastOwner
        case emptySelection
    }

    @Test(arguments: AuthorityLoss.allCases)
    func sameTokenCannotDiscloseOrCaptureAfterAuthorityLoss(loss: AuthorityLoss) async throws {
        let authority = Authority()
        let storage = RecordingDownloadStorage()
        try await PublicationWorkflowFixtures.withApp(
            storageProvider: storage,
            validator: QuestionnaireWorkerReply.validator(),
            grantorAuthority: .init { try await authority.fetch($0) }
        ) { app, researcher in
            let assignment = try await TaskCompletionFixture.assign(app: app, researcher: researcher)
            let token = try await FrozenTaskExportTests.exporter()
            let request = UUID()
            let study = assignment.study
            await storage.reset()
            let path = try await FrozenTaskExportTests.create(study, app: app, bearer: token, request: request)
            try #require(await storage.reads > 0)
            let ready = try await FrozenTaskExportTests.execute(path, app: app, bearer: token)
            try #require(ready.manifest.status == .ready)
            try #require(!ready.members.isEmpty && !ready.data.isEmpty)
            let pending = try await FrozenTaskExportTests.create(study, app: app, bearer: token)
            let absent = "\(apiBasePath)/studies/\(study)/exports/\(UUID())"
            let sql = try #require(app.db as? any SQLDatabase)
            let audits = try await sql.raw("SELECT id FROM audit_events").all().count

            await storage.reset()
            await authority.revoke(loss)
            try await Authority.apply(loss, on: app.db)

            let paths = [
                path, path + "/records", path + "/download", path + "/records?offset=9999",
                pending + "/records", pending + "/download", absent
            ]
            for route in paths {
                let denied = try await app.sendRequest(.GET, route) { $0.bearerAuth(token) }
                #expect(denied.status == loss.status, "GET \(route) after live authority loss")
                #expect(await storage.reads == 0)
            }
            for requestID in [request, UUID()] {
                let denied = try await FrozenStudyExportTests.create(study: study, request: requestID, app: app, bearer: token)
                #expect(denied.status == loss.status)
                #expect(await storage.reads == 0)
            }
            #expect(try await sql.raw("SELECT id FROM audit_events").all().count == audits)
            #expect(try await sql.raw("SELECT id FROM study_export_jobs").all().count == 2)
        }
    }

    @Test(arguments: SegmentScenario.allCases)
    private func archiveStopsBetweenSegments(_ scenario: SegmentScenario) async throws {
        let authority = Authority()
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(),
            grantorAuthority: .init { try await authority.fetch($0) }
        ) { app, researcher in
            let (study, enrollment) = try await Self.segmentFixture(scenario, app: app, researcher: researcher)
            let body = try await Self.segmentedArchive(study: study, scenario: scenario, on: app)
            var segments = body.makeAsyncIterator()
            let first = try await segments.next()
            try #require(first?.count == 512)

            let status: HTTPStatus
            switch scenario {
            case .authorityLossInEmptyExport:
                await authority.revoke(.exportGrants)
                try await Authority.apply(.exportGrants, on: app.db)
                status = .forbidden
            case .authorityUnavailableInClinicalExport:
                await authority.revoke(.providerUnavailable)
                status = .serviceUnavailable
            case .clinicalOwnerWithdraws, .taskOwnerWithdraws, .omissionOwnerWithdraws:
                try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: enrollment)
                }
                status = .forbidden
            }
            do {
                _ = try await segments.next()
                Issue.record("A second segment was requested after disclosure authority changed")
            } catch let error as TroveServer.ServerError {
                #expect(error.status.code == Int(status.code))
            }
            #expect(try await segments.next() == nil)
        }
    }

    @Test(arguments: [OwnerCapture.unrestricted, .explicitWithoutMembers])
    private func withdrawalStopsStatusAndSegment(_ capture: OwnerCapture) async throws {
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), grantorAuthority: FrozenStudyExportTests.live
        ) { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let study = fixture.studyIDs[0]
            let id = UUID()
            let actor = StudyExportOmissionCountTests.downloadResearcher
            let last = try await Self.sealOwnerPages(study: study, id: id, actor: actor, capture: capture, on: app.db)
            let service = app.grove[StudyService.self]
            let status = try await AuthContext.$current.withValue(actor) {
                try await service.studyExportManifest(studyID: study, id: id)
            }
            #expect(status.preparation == .queued)
            try await service.authorizeArchiveSegment(studyID: study, id: id, actor: actor)

            let sql = try #require(app.db as? any SQLDatabase)
            let audits = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM audit_events").first())
            try await sql.raw("UPDATE enrollments SET withdrawn_at = \(bind: Date()) WHERE id = \(bind: last)").run()
            await #expect {
                try await AuthContext.$current.withValue(actor) {
                    try await service.studyExportManifest(studyID: study, id: id)
                }
            } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
            await #expect {
                try await service.authorizeArchiveSegment(studyID: study, id: id, actor: actor)
            } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
            let after = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM audit_events").first())
            #expect(try audits.decode(column: "count", as: Int.self) == after.decode(column: "count", as: Int.self))
        }
    }

    @Test(arguments: [OwnerCapture.omittedLastOwner, .emptySelection])
    private func sealedCaptureCannotDiscloseUnselectedOwners(_ capture: OwnerCapture) async throws {
        try await PublicationWorkflowFixtures.withApp(grantorAuthority: FrozenStudyExportTests.live) { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let study = fixture.studyIDs[0]
            let id = UUID()
            let actor = StudyExportOmissionCountTests.downloadResearcher
            _ = try await Self.sealOwnerPages(study: study, id: id, actor: actor, capture: capture, on: app.db)
            let service = app.grove[StudyService.self]
            let sql = try #require(app.db as? any SQLDatabase)
            try #require(try await StudyExportDispatch(sql: sql).preparation(for: id) == .queued)
            let receipt = try await StudyExportCaptureStore(sql: sql).receipt(studyID: study, id: id)
            try #require(receipt.outputCount > 0)
            let audits = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM audit_events").first())

            await #expect {
                try await AuthContext.$current.withValue(actor) {
                    try await service.studyExportManifest(studyID: study, id: id)
                }
            } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
            await #expect {
                try await service.authorizeArchiveSegment(studyID: study, id: id, actor: actor)
            } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
            let after = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM audit_events").first())
            #expect(try audits.decode(column: "count", as: Int.self) == after.decode(column: "count", as: Int.self))
        }
    }

    @Test
    func captureRechecksAuthorityAfterReadingThePublication() async throws {
        let authority = Authority()
        let storage = RecordingDownloadStorage()
        try await PublicationWorkflowFixtures.withApp(
            storageProvider: storage,
            validator: QuestionnaireWorkerReply.validator(),
            grantorAuthority: .init { try await authority.fetch($0) }
        ) { app, researcher in
            let assignment = try await TaskCompletionFixture.assign(app: app, researcher: researcher)
            let token = try await FrozenTaskExportTests.exporter()
            let sql = try #require(app.db as? any SQLDatabase)
            let audits = try await sql.raw("SELECT id FROM audit_events").all().count
            await storage.reset { await authority.revoke(.providerUnavailable) }

            let denied = try await FrozenStudyExportTests.create(study: assignment.study, request: UUID(), app: app, bearer: token)
            #expect(denied.status == .serviceUnavailable)
            #expect(await storage.reads == 1)
            #expect(try await sql.raw("SELECT id FROM audit_events").all().count == audits)
            #expect(try await sql.raw("SELECT id FROM study_export_jobs").all().isEmpty)
            #expect(try await sql.raw("SELECT id FROM study_export_executions").all().isEmpty)
        }
    }
}


extension StudyExportDisclosureAuthorityTests {
    /// Give the guards a sealed capture without building payloads or an archive.
    private static func sealOwnerPages(
        study: UUID, id: UUID, actor: AuthContext, capture: OwnerCapture, on database: any Database
    ) async throws -> UUID {
        let count = capture == .unrestricted || capture == .omittedLastOwner ? 129 : 1
        let memberCount = capture == .explicitWithoutMembers ? 0 : count
        let owners = try (0..<count).map { offset in
            let enrollment = try #require(UUID(uuidString: String(format: "10000000-0000-0000-0000-%012d", offset + 1)))
            let participant = try #require(UUID(uuidString: String(format: "20000000-0000-0000-0000-%012d", count - offset)))
            return ExportMembership.Header.SubjectOwner(enrollmentID: enrollment, participantID: participant)
        }
        let last = try #require(owners.last).enrollmentID
        let selected: [ExportMembership.Header.SubjectOwner]? // swiftlint:disable:this discouraged_optional_collection
        switch capture {
        case .unrestricted: selected = nil
        case .explicitWithoutMembers: selected = owners
        case .omittedLastOwner: selected = Array(owners.dropLast())
        case .emptySelection: selected = []
        }
        var scope = ExportScope.full
        scope.subjectIds = selected?.map { $0.enrollmentID.uuidString }
        let header = ExportMembership.Header(
            studyID: study, id: id, projectionSeed: UUID(), capturedAt: Date(), versions: .current, scope: scope, subjectOwners: selected
        )
        let bytes = try JSONEncoder().encode(header)
        return try await database.transaction { transaction in
            let sql = try #require(transaction as? any SQLDatabase)
            try await sql.raw("INSERT INTO study_export_capture_builds (job_id) VALUES (\(bind: id))").run()
            for (offset, owner) in owners.enumerated() {
                let enrollment = owner.enrollmentID
                let participant = owner.participantID
                try await ParticipantFixtures.createParticipant(on: transaction, identityProviderId: participant.uuidString, id: participant)
                try await Enrollment(participantId: participant, studyId: study, currentRevision: 1, id: enrollment).create(on: transaction)
                guard offset < memberCount else { continue }
                try await sql.raw("""
                    INSERT INTO study_export_capture_members (job_id, kind, ordinal, participant_id, enrollment_id, member)
                    VALUES (\(bind: id), 'event', \(bind: offset + 1), \(bind: participant), \(bind: enrollment),
                        \(bind: Data(#"{"outputs":[{}]}"#.utf8)))
                    """)
                    .run()
            }
            try await sql.raw("""
                INSERT INTO study_export_jobs (id, study_id, request_id, membership, event_count, output_count)
                VALUES (\(bind: id), \(bind: study), \(bind: UUID()), \(bind: bytes), \(bind: memberCount), \(bind: memberCount))
                """)
                .run()
            try await StudyExportExecution(sql: sql).enqueue(id)
            try #require(try await StudyExportDispatch(sql: sql).enqueue(id, by: actor))
            return last
        }
    }

    private static func segmentFixture(
        _ scenario: SegmentScenario, app: Application, researcher: String?
    ) async throws -> (UUID, UUID) {
        if scenario == .taskOwnerWithdraws {
            let assignment = try await TaskCompletionFixture.assign(app: app, researcher: researcher)
            return (assignment.study, try assignment.task.enrollmentId.requireId())
        }
        let fixture = try await ClinicalEventStoreTests.prepare(on: app)
        switch scenario {
        case .authorityUnavailableInClinicalExport, .clinicalOwnerWithdraws:
            _ = try await StudyDataFixture.accept(fixture, on: app)
        case .omissionOwnerWithdraws:
            let omission = CollectionOmissionTests.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            let results = try await CollectionOmissionTests.submit([omission], fixture: fixture, on: app)
            try #require(results.first?.receipt != nil)
        case .authorityLossInEmptyExport, .taskOwnerWithdraws:
            break
        }
        return (fixture.studyIDs[0], fixture.enrollmentIDs[0])
    }

    private static func requireSegmentOutputCount(
        _ outputCount: Int, job: UUID, scenario: SegmentScenario, on sql: any SQLDatabase
    ) async throws {
        switch scenario {
        case .authorityLossInEmptyExport, .omissionOwnerWithdraws:
            try #require(outputCount == 0)
        case .authorityUnavailableInClinicalExport, .clinicalOwnerWithdraws:
            try #require(outputCount == 1)
        case .taskOwnerWithdraws:
            let row = try await sql.raw("""
                SELECT count(*) AS count FROM study_export_capture_members WHERE job_id = \(bind: job) AND kind = 'task'
                """)
                .first()
            let tasks = try #require(row).decode(column: "count", as: Int.self)
            try #require(tasks > 0 && outputCount == tasks)
        }
    }

    private static func segmentedArchive(
        study: UUID, scenario: SegmentScenario, on app: Application, browser: Bool = false
    ) async throws -> HTTPBody {
        let sql = try #require(app.db as? any SQLDatabase)
        let service = app.grove[StudyService.self]
        let actor = StudyExportOmissionCountTests.downloadResearcher
        let request = Components.Schemas.FrozenExportRequest(requestId: UUID().uuidString, versions: .current)
        let capture = try await AuthContext.$current.withValue(actor) {
            try await service.createStudyExport(studyID: study, input: request)
        }
        let id = try capture.id.requireId()
        try await Self.requireSegmentOutputCount(capture.outputCount, job: id, scenario: scenario, on: sql)
        _ = try await AuthContext.$current.withValue(actor) {
            try await service.queueStudyExport(studyID: study, id: id)
        }
        let progress = try await AuthContext.$current.withValue(actor) {
            try await service.studyExportManifest(studyID: study, id: id)
        }
        #expect(progress.status == .queued && progress.preparation == .queued && progress.outputCount == capture.outputCount)
        let omissions = try await sql.raw("""
            SELECT ordinal FROM study_export_capture_members WHERE job_id = \(bind: id) AND kind = 'omission-evidence'
            """)
            .all()
        try #require(omissions.count == (scenario == .omissionOwnerWithdraws ? 1 : 0))
        let manifest = try await AuthContext.$current.withValue(actor) {
            try await service.executeStudyExport(studyID: study, id: id, archiveSegmentSize: 512)
        }
        let byteCount = try #require(manifest.byteCount)
        try #require(byteCount > 512)
        if browser {
            return try await Self.browserArchive(study: study, id: id, manifest: manifest, on: app)
        }
        return try await AuthContext.$current.withValue(actor) {
            try await service.downloadStudyExport(studyID: study, id: id)
        }
    }

    private static func browserArchive(
        study: UUID, id: UUID, manifest: Components.Schemas.FrozenExport, on app: Application
    ) async throws -> HTTPBody {
        let actor = AuthContext(
            issuer: TestApp.researcherIssuer,
            subject: "researcher-test-user",
            email: "researcher@example.test",
            roles: [],
            realm: .researcher,
            participantRole: TestApp.participantRole,
            executingClientID: KeycloakClientPolicy.defaultDashboardClientID,
            tokenExpiresAt: Date().addingTimeInterval(60),
            sessionID: UUID().uuidString
        )
        let downloads = try StudyExportBrowserDownloads(
            database: app.db,
            configuration: .init(
                identity: .init(
                    participantRole: TestApp.participantRole,
                    clientPolicy: .production,
                    auditConfiguration: .init(applicationRevision: "test-revision")
                ),
                authorizeSession: { _ in }
            )
        )
        let controller = Controller(grove: app.grove, browserDownloads: downloads)
        let target = Operations.CreateStudyExportBrowserDownload.Input.Path(studyId: study.uuidString, exportId: id.uuidString)
        let grant = try await AuthContext.$current.withValue(actor) {
            try await controller.createStudyExportBrowserDownload(.init(
                path: target,
                body: .json(.init(byteCount: String(try #require(manifest.byteCount)), sha256: try #require(manifest.sha256)))
            ))
        }
        let response = try await controller.redeemStudyExportBrowserDownload(.init(
            path: .init(studyId: target.studyId, exportId: target.exportId),
            body: .urlEncodedForm(.init(capability: grant.ok.body.json.capability))
        ))
        return try response.ok.body.binary
    }
}


extension StudyExportDisclosureAuthorityTests {
    @Test
    func browserAttachmentWithholdsNextSegmentAfterDataReaderRevocation() async throws {
        let authority = Authority()
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(),
            grantorAuthority: .init { try await authority.fetch($0) }
        ) { app, researcher in
            let (study, _) = try await Self.segmentFixture(.authorityLossInEmptyExport, app: app, researcher: researcher)
            let body = try await Self.segmentedArchive(study: study, scenario: .authorityLossInEmptyExport, on: app, browser: true)
            var segments = body.makeAsyncIterator()
            let first = try await segments.next()
            try #require(first?.count == 512)

            await authority.revoke(.exportGrants)
            try await Authority.apply(.exportGrants, on: app.db)

            await #expect {
                _ = try await segments.next()
            } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
        }
    }
}
