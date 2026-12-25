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


struct StudyExportOmissionCountTests {
    private struct CountRow: Decodable, Equatable {
        let code: String
        let count: Int
    }

    private struct Summary: Decodable, Equatable {
        let distinctOmittedRecordCount: Int
        let path: String
    }

    private struct Manifest: Decodable {
        struct Capture: Decodable {
            let omissions: Summary
        }

        struct File: Decodable {
            let path: String
            let sha256: String
        }

        let capture: Capture
        let files: [File]
    }

    private struct Codebook: Decodable {
        let omissions: Summary
    }

    private enum Forgery: CaseIterable, Sendable {
        case differentStudy, outsideEffectiveScope, beforeReceipt, alteredReason, missingEvidence, extraEvidence, staleWatermark
    }

    private static let groups = ["/Test Group/researcher", "/Test Group/data-reader", "/Test Group/principal-investigator"]
    private static let primary = "mobile-input.value-outside-domain"
    private static let secondary = "mobile-input.value-shape-invalid"
    private static let sourceOffset = "mobile-omission.source-offset"
    private static let unmodeledMetadata = "mobile-omission.unmodeled-metadata"
    static let downloadResearcher = AuthContext(
        issuer: TestApp.issuer,
        subject: "researcher-test-user",
        email: "researcher@example.test",
        roles: [TestApp.researcherRole],
        groups: groups,
        researcherRole: TestApp.researcherRole,
        participantRole: TestApp.participantRole
    )

    @Test(arguments: Forgery.allCases)
    private func sealedCaptureRejectsForgedOrMissingEvidence(_ forgery: Forgery) async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: FrozenStudyExportTests.live) { app, bearer in
            guard let job = try await Self.forgedSeal(forgery, on: app) else {
                return
            }
            let path = "\(apiBasePath)/studies/\(job.studyID)/exports/\(job.id)"
            let download = try await app.sendRequest(.GET, path + "/download") { $0.bearerAuth(bearer) }
            #expect(download.status == (forgery == .differentStudy ? .forbidden : .internalServerError))
            #expect(!String(decoding: download.body.readableBytesView, as: UTF8.self).contains("omission-counts.ndjson"))
        }
    }

    @Test
    func targetAcceptanceHasAnIndependentCutoff() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let measuredAt = Date()
            let retained = CollectionOmissionTests.omission(source: fixture.source, consents: [fixture.consentIDs[0]], start: measuredAt)
            let results = try await CollectionOmissionTests.submit([retained], fixture: fixture, on: app)
            let receivedAt = try #require(results.first?.receipt?.receivedAt)
            var expanded = retained
            expanded.consentIds = fixture.consentIDs.map(\.uuidString)
            let retries = try await CollectionOmissionTests.submit([expanded], fixture: fixture, on: app)
            try #require(retries.first?.receipt != nil)

            let sql = try #require(app.db as? any SQLDatabase)
            let scope = try Self.scope(measuredAt: measuredAt, enrollmentID: fixture.enrollmentIDs[1])
            let study = fixture.studyIDs[1]
            let atReceipt = Self.header(study: study, capturedAt: receivedAt, scope: scope.value)
            let afterTarget = Self.header(study: study, capturedAt: Date().addingTimeInterval(1), scope: scope.value)
            let documentsOnly = try ExportScope(.init(tasksAndQuestionnaires: false, allMeasurements: false, clinicalDocuments: true))
            let wrongSubject = try Self.scope(measuredAt: measuredAt, enrollmentID: fixture.enrollmentIDs[0])
            let watermark = try await StudyExportCaptureStore(sql: sql).omissionWatermark(studyID: study)
            #expect(try await StudyExportOmissionCounts.page(atReceipt, scope: scope, through: watermark, after: nil, on: sql).isEmpty)
            #expect(try await StudyExportOmissionCounts.page(afterTarget, scope: scope, through: watermark, after: nil, on: sql).count == 1)
            #expect(try await StudyExportOmissionCounts.page(afterTarget, scope: documentsOnly, through: watermark, after: nil, on: sql).isEmpty)
            #expect(try await StudyExportOmissionCounts.page(afterTarget, scope: wrongSubject, through: watermark, after: nil, on: sql).isEmpty)
        }
    }

    @Test
    func admittedReasonsAreImmutableWhileTargetExpansionKeepsTheArchive() async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: FrozenStudyExportTests.live) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let retained = CollectionOmissionTests.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            let results = try await CollectionOmissionTests.submit([retained], fixture: fixture, on: app)
            try #require(results.first?.receipt != nil)
            let sql = try #require(app.db as? any SQLDatabase)
            let study = fixture.studyIDs[0]
            let created = try await FrozenStudyExportTests.create(study: study, request: UUID(), app: app, bearer: bearer)
            try #require(created.status == .ok)
            let id = try FrozenStudyExportTests.manifest(created).id.requireId()
            let bytes = try await Self.regenerate(study: study, id: id, app: app)
            let changes: [SQLQueryString] = [
                """
                INSERT INTO collection_omission_reasons (omission_id, ordinal, code, location)
                SELECT id, 1, \(bind: Self.secondary), 'HKSample.value' FROM collection_omissions
                """,
                "UPDATE collection_omission_reasons SET code = \(bind: Self.secondary)",
                "DELETE FROM collection_omission_reasons"
            ]
            for change in changes {
                await #expect(throws: (any Error).self) { try await sql.raw(change).run() }
            }

            if sql.dialect.name == "sqlite" {
                try await Self.expectTargetRowIDReplacementRejected(on: sql)
            }
            var expanded = retained
            expanded.consentIds = fixture.consentIDs.map(\.uuidString)
            let retries = try await CollectionOmissionTests.submit([expanded], fixture: fixture, on: app)
            try #require(retries.first?.receipt != nil)
            #expect(try await sql.raw("SELECT consent_id FROM collection_omission_targets").all().count == 2)
            #expect(try await Self.regenerate(study: study, id: id, app: app) == bytes)
        }
    }

    @Test(arguments: [0, 129])
    func omissionArchiveRegeneratesExactlyAndFencesWithdrawal(total: Int) async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: FrozenStudyExportTests.live) { app, bearer in
            let measuredAt = Date().addingTimeInterval(-60)
            let fixture = try await Self.prepareArchiveFixture(at: measuredAt, on: app)
            let study = fixture.studyIDs[0]
            let consents = [fixture.consentIDs[0]]
            try await Self.admit(total, consents: consents, measuredAt: measuredAt, fixture: fixture, app: app)
            let request = UUID()
            let created = try await FrozenStudyExportTests.create(study: study, request: request, app: app, bearer: bearer)
            try #require(created.status == .ok)
            let id = try FrozenStudyExportTests.manifest(created).id.requireId()
            let path = "\(apiBasePath)/studies/\(study)/exports/\(id)"
            try await Self.admit(1, consents: consents, measuredAt: measuredAt, fixture: fixture, app: app)
            let execution = try await app.sendRequest(.POST, path + "/execution?background=false") { $0.bearerAuth(bearer) }
            try #require(execution.status == .ok)
            let first = try await app.sendRequest(.GET, path + "/download") { $0.bearerAuth(bearer) }
            try #require(first.status == .ok)
            let bytes = Data(first.body.readableBytesView)
            try Self.checkArchive(bytes, total: total)
            #expect(try await Self.regenerate(study: study, id: id, app: app) == bytes)
            let replay = try await FrozenStudyExportTests.create(study: study, request: request, app: app, bearer: bearer)
            #expect(try FrozenStudyExportTests.manifest(replay) == FrozenStudyExportTests.manifest(execution))
            if total > 0 {
                let body = try await AuthContext.$current.withValue(Self.downloadResearcher) {
                    try await app.grove[StudyService.self].openArchiveDownload(studyID: study, id: id).body
                }
                try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: fixture.enrollmentIDs[0])
                }
                await #expect(throws: TroveServer.ServerError.self) { _ = try await Data(collecting: body, upTo: bytes.count) }
                try await app.test(.GET, path + "/download", beforeRequest: { $0.bearerAuth(bearer) }) { #expect($0.status == .forbidden) }
            }
        }
    }

    @Test(arguments: [false, true])
    func laterAdmissionWithTheSameStoredTimestampDoesNotChangeTheSeal(expandTarget: Bool) async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: FrozenStudyExportTests.live) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let study = fixture.studyIDs[0]
            let capturedAt = Date().flooredToSecond.addingTimeInterval(2)
            let measuredAt = Date()
            let selected = CollectionOmissionTests.omission(source: fixture.source, consents: [fixture.consentIDs[0]], start: measuredAt)
            try await Self.retain(selected, receivedAt: capturedAt, fixture: fixture, on: app)
            var later = CollectionOmissionTests.omission(
                source: fixture.source, consents: [fixture.consentIDs[expandTarget ? 1 : 0]], start: measuredAt
            )
            if expandTarget {
                try await Self.retain(later, receivedAt: capturedAt, fixture: fixture, on: app)
                later.consentIds.append(fixture.consentIDs[0].uuidString)
            }

            let service = app.grove[StudyService.self]
            let request = Components.Schemas.FrozenExportRequest(requestId: UUID().uuidString, versions: .current)
            let captured = try await AuthContext.$current.withValue(Self.downloadResearcher) {
                try await TaskClock.$source.withValue({ capturedAt }) {
                    try await service.createStudyExport(studyID: study, input: request)
                }
            }
            let id = try captured.id.requireId()
            let sql = try #require(app.db as? any SQLDatabase)
            let before = try await Self.regenerate(study: study, id: id, app: app)
            let laterAt = Date(timeIntervalSinceReferenceDate: capturedAt.timeIntervalSinceReferenceDate.nextUp)
            #expect(laterAt > capturedAt)
            try await Self.retain(later, receivedAt: laterAt, fixture: fixture, on: app)
            try await Self.requireTimestampCollision(study: study, capturedAt: captured.capturedAt, on: sql)
            #expect(try await Self.regenerate(study: study, id: id, app: app) == before)
            let path = "\(apiBasePath)/studies/\(study)/exports/\(id)"
            let executed = try await app.sendRequest(.POST, path + "/execution?background=false") { $0.bearerAuth(bearer) }
            try #require(executed.status == .ok)
            let download = try await app.sendRequest(.GET, path + "/download") { $0.bearerAuth(bearer) }
            try #require(download.status == .ok)
            #expect(Data(download.body.readableBytesView) == before)
        }
    }

    @Test
    func archiveWriterRejectsSecondOmissionMember() async throws {
        var writer = StudyExportArchiveWriter { _ in }
        _ = try await writer.append(.omissionCounts, byteCount: 0) { _ in Data() }
        await #expect(throws: StudyExportArchiveWriter.Failure.duplicateOmissionCounts) {
            _ = try await writer.append(.omissionCounts, byteCount: 0) { _ in Data() }
        }
    }
}


extension StudyExportOmissionCountTests {
    private static func forgedSeal(_ forgery: Forgery, on app: Application) async throws -> ExportMembership.Header? {
        let fixture = try await ClinicalEventStoreTests.prepare(on: app)
        let measuredAt = Date()
        let retained = CollectionOmissionTests.omission(source: fixture.source, consents: [fixture.consentIDs[0]], start: measuredAt)
        let results = try await CollectionOmissionTests.submit([retained], fixture: fixture, on: app)
        let receivedAt = try #require(results.first?.receipt?.receivedAt)
        let sql = try #require(app.db as? any SQLDatabase)
        let full = try ExportScope(nil)
        let source = Self.header(study: fixture.studyIDs[0], capturedAt: receivedAt.addingTimeInterval(1))
        let store = StudyExportCaptureStore(sql: sql)
        let watermark = try await store.omissionWatermark(studyID: source.studyID)
        let page = try await StudyExportOmissionCounts.page(source, scope: full, through: watermark, after: nil, on: sql)
        let evidence = try #require(page.first)
        let selection = forgery == .outsideEffectiveScope
            ? try Self.scope(measuredAt: measuredAt.addingTimeInterval(-2), enrollmentID: evidence.enrollmentID) : full
        var job = Self.header(
            study: forgery == .differentStudy ? fixture.studyIDs[1] : source.studyID,
            capturedAt: forgery == .beforeReceipt ? receivedAt.addingTimeInterval(-0.5) : source.capturedAt,
            scope: selection.value
        )
        job.subjectOwners = try await selection.sealSubjectOwners(studyID: job.studyID, on: sql)

        let bytes = try StudyExportCaptureStore.Writer.omissionEncoder().encode(evidence)
        if forgery == .staleWatermark {
            await #expect(throws: (any Error).self) {
                try await Self.seal(job, evidence: evidence, members: [], watermark: 0, on: app)
            }
            #expect(try await sql.raw("SELECT id FROM study_export_jobs WHERE id = \(bind: job.id)").all().isEmpty)
            return nil
        }
        let members: [Data] = switch forgery {
        case .missingEvidence:
            []
        case .extraEvidence:
            [bytes, bytes]
        case .alteredReason:
            [Data(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: Self.primary, with: Self.secondary).utf8)]
        default:
            [bytes]
        }
        let jobWatermark = try await store.omissionWatermark(studyID: job.studyID)
        try await Self.seal(job, evidence: evidence, members: members, watermark: jobWatermark, on: app)
        return job
    }

    private static func expectTargetRowIDReplacementRejected(on sql: any SQLDatabase) async throws {
        let original = try #require(try await sql.raw("SELECT consent_id, admission_ordinal FROM collection_omission_targets").first())
        let consent = try original.decode(column: "consent_id", as: UUID.self)
        let ordinal = try original.decode(column: "admission_ordinal", as: Int64.self)
        await #expect {
            try await sql.raw("""
                INSERT OR REPLACE INTO collection_omission_targets (
                    rowid, omission_id, consent_id, enrollment_id, study_id, participant_id,
                    publication_id, revision, accepted_at, admission_ordinal
                )
                SELECT rowid, omission_id, \(bind: UUID()), enrollment_id, study_id, participant_id,
                    publication_id, revision, accepted_at, admission_ordinal + 1
                FROM collection_omission_targets
                """)
                .run()
        } throws: { String(describing: $0).contains("Omission target must append to the study admission order") }
        let rows = try await sql.raw("SELECT consent_id, admission_ordinal FROM collection_omission_targets").all()
        try #require(rows.count == 1)
        #expect(try rows[0].decode(column: "consent_id", as: UUID.self) == consent)
        #expect(try rows[0].decode(column: "admission_ordinal", as: Int64.self) == ordinal)
    }

    private static func scope(measuredAt: Date, enrollmentID: UUID) throws -> ExportScope {
        try ExportScope(.init(
            tasksAndQuestionnaires: false,
            allMeasurements: false,
            measurementTypes: [.init(profile: CollectionObservationProfile.heartRate.rawValue)],
            clinicalDocuments: false,
            start: measuredAt.addingTimeInterval(-0.25),
            end: measuredAt.addingTimeInterval(0.25),
            subjectIds: [enrollmentID.uuidString]
        ))
    }

    private static func header(
        study: UUID, capturedAt: Date, scope: ExportScope.Value = ExportScope.full
    ) -> ExportMembership.Header {
        .init(studyID: study, id: UUID(), projectionSeed: UUID(), capturedAt: capturedAt, versions: .current, scope: scope)
    }

    private static func seal(
        _ job: ExportMembership.Header, evidence: StudyExportOmissionEvidence, members: [Data], watermark: Int64, on app: Application
    ) async throws {
        try await app.db.transaction { database in
            let sql = try #require(database as? any SQLDatabase)
            let header = try JSONEncoder().encode(job)
            try await sql.raw("INSERT INTO study_export_capture_builds (job_id) VALUES (\(bind: job.id))").run()
            for (offset, member) in members.enumerated() {
                try await sql.raw("""
                    INSERT INTO study_export_capture_members (job_id, kind, ordinal, participant_id, enrollment_id, member)
                    VALUES (\(bind: job.id), 'omission-evidence', \(bind: offset + 1), \(bind: evidence.participantID), \(bind: evidence.enrollmentID), \(bind: member))
                    """)
                    .run()
            }
            try await sql.raw("""
                INSERT INTO study_export_jobs (id, study_id, request_id, membership, omission_evidence_rows, omission_watermark)
                VALUES (\(bind: job.id), \(bind: job.studyID), \(bind: UUID()), \(bind: header), \(bind: members.count), \(bind: watermark))
                """)
                .run()
        }
    }

    private static func prepareArchiveFixture(at measuredAt: Date, on app: Application) async throws -> ClinicalEventStoreTests.Fixture {
        try await ClinicalEventStoreTests.prepare(
            on: app,
            profile: CollectionObservationProfile.sleepStage.rawValue,
            measurementWindow: .init(
                calendar: .gregorian,
                timeZone: "UTC",
                start: .absolute(.init(_type: .absolute, date: measuredAt.addingTimeInterval(-60))),
                end: measuredAt.addingTimeInterval(30)
            )
        )
    }

    private static func admit(
        _ total: Int, consents: [UUID], measuredAt: Date, fixture: ClinicalEventStoreTests.Fixture, app: Application
    ) async throws {
        let profile = CollectionObservationProfile.sleepStage
        let token = try #require(profile.nativeSourceTypeIdentifier)
        for offset in stride(from: 0, to: total, by: 16) {
            let entries = (offset..<min(offset + 16, total)).map { _ in
                var omission = CollectionOmissionTests.omission(
                    source: fixture.source,
                    consents: consents,
                    start: measuredAt,
                    profile: profile.rawValue,
                    sourceType: token,
                    reasons: [
                        .init(code: sourceOffset, location: "Observation.effectivePeriod.start"),
                        .init(code: sourceOffset, location: "Observation.effectivePeriod.end"),
                        .init(code: unmodeledMetadata, location: "HKSample.metadata")
                    ],
                    kind: .fieldsOmitted
                )
                omission.record.effectiveEnd = measuredAt.addingTimeInterval(5)
                return CollectionOmissionTests.identified(omission, source: fixture.source)
            }
            let results = try await CollectionOmissionTests.submit(entries, fixture: fixture, on: app)
            try #require(results.count == entries.count && results.allSatisfy { $0.receipt != nil })
        }
    }

    private static func checkArchive(_ bytes: Data, total: Int) throws {
        let archive = try TarArchiveFixture.extract(bytes)
        let file = try #require(archive.entries.first { $0.path == "omission-counts.ndjson" })
        let rows = try file.bytes.split(separator: 0x0A).map { try JSONDecoder().decode(CountRow.self, from: Data($0)) }
        #expect(rows == (total == 0 ? [] : [.init(code: sourceOffset, count: total), .init(code: unmodeledMetadata, count: total)]))
        let embedded = try #require(archive.entries.last)
        let manifest = try JSONDecoder().decode(Manifest.self, from: embedded.bytes)
        let codebookFile = try #require(archive.entries.first { $0.path == "codebook.json" })
        let codebook = try JSONDecoder().decode(Codebook.self, from: codebookFile.bytes)
        let summary = Summary(distinctOmittedRecordCount: total, path: file.path)
        #expect(manifest.capture.omissions == summary && codebook.omissions == summary)
        #expect(manifest.files.first { $0.path == file.path }?.sha256 == file.sha256)
    }

    private static func regenerate(study: UUID, id: UUID, app: Application) async throws -> Data {
        let sql = try #require(app.db as? any SQLDatabase)
        let store = StudyExportCaptureStore(sql: sql)
        let receipt = try await store.receipt(studyID: study, id: id)
        let scope = try ExportScope(receipt.header.scope)
        try await store.verifyOmissionEvidence(receipt, scope: scope)
        var file = try FrozenExportFile(snapshot: receipt.header, outputCount: 0)
        try await file.renderOmissions(jobID: id, on: sql)
        let storage = app.grove[ObjectStorageService.self]
        let sink = try StudyExportArchiveSink(storage: storage, jobID: id)
        try await file.writeArchive(to: sink)
        let content = try await sink.finish()
        return try await Data(collecting: content.download(from: storage), upTo: 32 * 1024)
    }

    private static func requireTimestampCollision(study: UUID, capturedAt: Date, on sql: any SQLDatabase) async throws {
        let row = try await sql.raw("""
            SELECT COUNT(*) AS count FROM collection_omission_targets WHERE study_id = \(bind: study) AND accepted_at = \(bind: capturedAt)
            """)
            .first()
        let count = try #require(row).decode(column: "count", as: Int.self)
        try #require(count == 2)
    }

    private static func retain(
        _ submission: Components.Schemas.CollectionOmission, receivedAt: Date, fixture: ClinicalEventStoreTests.Fixture, on app: Application
    ) async throws {
        let entry = try CollectionOmissionEntry(submission)
        let context = ClinicalEventStoreTests.participant
        try await app.db.transaction { database in
            let source = try await ClinicalEventStore(database: database).lockSourceOwner(
                sourceID: fixture.source.id, context: context, on: database
            )
            _ = try await CollectionOmissionStore(
                database: database, source: source, auditContext: context.auditContext, providerConnection: nil
            ).retain(entry, receivedAt: receivedAt)
        }
    }
}
