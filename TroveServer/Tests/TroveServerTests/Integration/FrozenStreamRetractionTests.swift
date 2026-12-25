// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import OpenAPIRuntime
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


struct FrozenStreamRetractionTests {
    static func browserRetraction(
        capturedRecord: Bool, owner: String, app: Application
    ) async throws -> (export: FrozenTaskExportTests.Export, change: @Sendable () async throws -> Void) {
        let fixture = try await ClinicalEventStoreTests.prepare(on: app)
        let study = fixture.studyIDs[0]
        let captured = try await StudyDataFixture.accept(fixture, on: app)
        let path = try await FrozenTaskExportTests.create(study, app: app, bearer: owner)
        let export = try await FrozenTaskExportTests.execute(path, app: app, bearer: owner)
        let event = if capturedRecord {
            captured
        } else {
            try await StudyDataFixture.accept(fixture, on: app, sequence: 51, recordID: "outside-browser-capture")
        }
        return (export, { try await StudyDataFixture.retract(event, fixture: fixture, on: app, sequence: 52) })
    }

    private static func download(
        study: UUID, app: Application, bearer: String?
    ) async throws -> (id: UUID, body: HTTPBody) {
        let id = try await readyExport(study: study, app: app, bearer: bearer)
        let service = app.grove[StudyService.self]
        let body = try await AuthContext.$current.withValue(StudyExportOmissionCountTests.downloadResearcher) {
            try await service.openArchiveDownload(studyID: study, id: id).body
        }
        return (id, body)
    }

    private static func readyExport(study: UUID, app: Application, bearer: String?) async throws -> UUID {
        let created = try await FrozenStudyExportTests.create(study: study, request: UUID(), app: app, bearer: bearer)
        try #require(created.status == .ok)
        let id = try FrozenStudyExportTests.manifest(created).id.requireId()
        let service = app.grove[StudyService.self]
        let manifest = try await AuthContext.$current.withValue(StudyExportOmissionCountTests.downloadResearcher) {
            try await service.executeStudyExport(studyID: study, id: id, archiveSegmentSize: 512)
        }
        try #require((manifest.byteCount ?? 0) > 2048)
        return id
    }

    private static func queuedExport(
        study: UUID, app: Application, bearer: String?, versions: Components.Schemas.StudyDataVersions = .current
    ) async throws -> UUID {
        let created = try await FrozenStudyExportTests.create(study: study, request: UUID(), app: app, bearer: bearer, versions: versions)
        try #require(created.status == .ok)
        let id = try FrozenStudyExportTests.manifest(created).id.requireId()
        _ = try await AuthContext.$current.withValue(StudyExportOmissionCountTests.downloadResearcher) {
            try await app.grove[StudyService.self].queueStudyExport(studyID: study, id: id)
        }
        return id
    }

    /// Returns once the writer holds the participant and the enrollment. It commits when the stream ends.
    private static func openWriter(
        _ fixture: ClinicalEventStoreTests.Fixture, withdraws: Bool, until release: AsyncStream<Void>, on app: Application
    ) async -> Task<Void, any Error> {
        let locked = AsyncStream<Void>.makeStream()
        let writer = Task {
            defer { locked.continuation.finish() }
            try await app.db.transaction { database in
                let repository = ConsentRepository(database: database)
                _ = try await repository.lockParticipant(id: fixture.source.participantID, on: database)
                let enrollment = try await repository.lockEnrollment(id: fixture.enrollmentIDs[0], on: database)
                if withdraws {
                    enrollment.withdrawnAt = Date()
                    try await enrollment.save(on: database)
                }
                locked.continuation.finish()
                for await _ in release {}
            }
        }
        for await _ in locked.stream {}
        return writer
    }

    private static func waitForLockChain(on sql: any SQLDatabase, depth: Int = 1) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            let blocked = try await sql.raw("""
                WITH RECURSIVE waiting(pid, distance) AS (
                    SELECT pg_backend_pid(), 0
                    UNION ALL
                    SELECT l.pid, w.distance + 1 FROM pg_locks l JOIN waiting w ON w.pid = ANY(pg_blocking_pids(l.pid))
                    WHERE NOT l.granted AND w.distance < \(bind: depth)
                )
                SELECT 1 FROM waiting WHERE distance = \(bind: depth) LIMIT 1
                """)
                .first()
            if blocked != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(Bool(false), "Expected the request to wait for the participant writer")
    }

    private static func holdUncapturedRetraction(on sql: any SQLDatabase) async throws {
        // This trigger is confined to the disposable test database. The normal acceptance transaction still owns the participant lock.
        try await sql.raw("""
            CREATE FUNCTION wait_for_stream_retraction_test() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                PERFORM pg_advisory_xact_lock(584231);
                RETURN NEW;
            END;
            $$
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER wait_for_stream_retraction_test AFTER INSERT ON clinical_record_retractions
            FOR EACH ROW EXECUTE FUNCTION wait_for_stream_retraction_test()
            """)
            .run()
    }

    private static func fillFirstCapturePage(
        _ fixture: ClinicalEventStoreTests.Fixture, on app: Application
    ) async throws -> [ValidatedExchangeEvent] {
        var events: [ValidatedExchangeEvent] = []
        for sequence: UInt64 in 100..<115 {
            try await events.append(StudyDataFixture.accept(fixture, on: app, sequence: sequence, recordID: "capture-control-\(sequence)"))
        }
        return events
    }

    private static func requireLaterCapturePage(
        job: UUID, contains captured: ValidatedExchangeEvent, on database: any SQLDatabase
    ) async throws {
        let row = try #require(try await database.raw("""
            SELECT member FROM study_export_capture_members WHERE job_id = \(bind: job) AND kind = 'event' AND ordinal = 17
            """)
            .first())
        let member = try JSONDecoder().decode(StudyExportCaptureStore.Event.self, from: row.decode(column: "member", as: Data.self))
        try #require(member.outputs.map(\.fullURL) == captured.outputs.map(\.fullURL))
    }

    private static func checkFreshReads(
        study: UUID, path: String, remaining: [ValidatedExchangeEvent], app: Application, bearer: String?
    ) async throws {
        try await app.test(.GET, "\(apiBasePath)/studies/\(study)/data?observationsOnly=true", beforeRequest: { $0.bearerAuth(bearer) }) { response in
            #expect(response.status == .ok)
            let page = try response.content.decode(Components.Schemas.StudyDataPage.self)
            #expect(page.records.count == remaining.count)
        }
        let page = try await StudyDataQuery(database: app.db).page(studyID: study, filter: .init())
        #expect(Set(page.outputs.map(\.fullURL)) == Set(remaining.flatMap(\.outputs).map(\.fullURL)))
        try await app.test(.GET, path + "/download", beforeRequest: { $0.bearerAuth(bearer) }) {
            #expect($0.status == .forbidden)
        }
    }

    @Test
    func directArchiveStopsOnlyForARetractionOfACapturedRecord() async throws {
        try await TestApp.withApp(
            token: .researcher(groups: FrozenStudyExportTests.groups), grantorAuthority: FrozenStudyExportTests.live
        ) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let captured = try await StudyDataFixture.accept(fixture, on: app)
            let reversed = try await StudyDataFixture.accept(fixture, on: app, sequence: 51, recordID: "reversed-capture-member")
            let others = try await Self.fillFirstCapturePage(fixture, on: app)
            let study = fixture.studyIDs[0]
            let download = try await Self.download(study: study, app: app, bearer: bearer)
            try await Self.requireLaterCapturePage(job: download.id, contains: captured, on: #require(app.db as? any SQLDatabase))
            var segments = download.body.makeAsyncIterator()
            try #require(try await segments.next()?.count == 512)

            let store = ClinicalEventStore(database: app.db)
            let cleared = try await StudyDataFixture.retract(reversed, fixture: fixture, on: app, sequence: 52)
            try #require(try await store.reverseRetraction(eventID: cleared.eventID, auditContext: .retractionReversal()))
            try #require(try await segments.next()?.count == 512)

            // This record has the same source, participant and study, but was admitted after capture.
            let unrelated = try await StudyDataFixture.accept(fixture, on: app, sequence: 53, recordID: "outside-capture")
            let outside = try await StudyDataFixture.retract(unrelated, fixture: fixture, on: app, sequence: 54)
            try #require(try await segments.next()?.count == 512)

            // Reversing one tombstone and adding another keeps the active count unchanged.
            try #require(try await store.reverseRetraction(eventID: outside.eventID, auditContext: .retractionReversal()))
            try await StudyDataFixture.retract(captured, fixture: fixture, on: app, sequence: 55)
            let path = "\(apiBasePath)/studies/\(study)/exports/\(download.id)"
            try await Self.checkFreshReads(study: study, path: path, remaining: [unrelated, reversed] + others, app: app, bearer: bearer)
            await #expect {
                _ = try await segments.next()
            } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
            #expect(try await segments.next() == nil)
        }
    }
}


extension FrozenStreamRetractionTests {
    /// Both captured versions belong to one source record. The preparation is refused at its next status request and not only when
    /// it is published.
    @Test
    func aRetractionAfterCaptureStopsTheStatusOfAWaitingExport() async throws {
        try await TestApp.withApp(
            token: .researcher(groups: FrozenStudyExportTests.groups), grantorAuthority: FrozenStudyExportTests.live
        ) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let store = ClinicalEventStore(database: app.db)
            try await StudyDataFixture.accept(fixture, on: app, sequence: 1)
            let captured = try await StudyDataFixture.accept(fixture, on: app, sequence: 2)
            let study = fixture.studyIDs[0]
            let id = try await Self.queuedExport(study: study, app: app, bearer: bearer, versions: .history)
            let sql = try #require(app.db as? any SQLDatabase)
            let members = try await sql.raw("SELECT record_id FROM study_export_capture_members WHERE kind = 'event'").all()
            #expect(members.count == 2)
            #expect(Set(try members.map { try $0.decode(column: "record_id", as: UUID.self) }).count == 1)

            let status = {
                try await AuthContext.$current.withValue(StudyExportOmissionCountTests.downloadResearcher) {
                    try await app.grove[StudyService.self].studyExportManifest(studyID: study, id: id).preparation
                }
            }
            #expect(try await status() == .queued)
            let retraction = try await StudyDataFixture.retract(captured, fixture: fixture, on: app)
            await #expect {
                _ = try await status()
            } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
            try #require(try await store.reverseRetraction(eventID: retraction.eventID, auditContext: .retractionReversal()))
            #expect(try await status() == .queued)
        }
    }

    /// The researcher's access is checked after the retractions, so the retraction commits between the two.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TROVE_TEST_POSTGRES_PORT"] != nil, "Requires a disposable PostgreSQL database"))
    func aRetractionDuringTheCheckOfAPartStopsTheNextOne() async throws {
        let gate = ExportGate()
        try await TestApp.withApp(
            token: .researcher(groups: FrozenStudyExportTests.groups), grantorAuthority: gate.authority(), repeatableReadDefault: true
        ) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let captured = try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let id = try await Self.readyExport(study: study, app: app, bearer: bearer)
            let service = app.grove[StudyService.self]
            let authorize: @Sendable () async throws -> Void = {
                try await service.authorizeArchiveSegment(studyID: study, id: id, actor: StudyExportOmissionCountTests.downloadResearcher)
            }
            await gate.arm()
            let part = try await gate.hold(authorize, while: {
                try await StudyDataFixture.retract(captured, fixture: fixture, on: app)
            })
            try part.get()
            await #expect { try await authorize() } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
        }
    }

    /// The writer has changed the participant's records but not committed. A part and the status of a waiting export do not
    /// wait for it. The next part sees the committed change, also when the database defaults to repeatable reads.
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["TROVE_TEST_POSTGRES_PORT"] != nil, "Requires a disposable PostgreSQL database"),
        arguments: [true, false]
    )
    func segmentIgnoresAnOpenWriterAndStopsAfterItsCommit(withdraws: Bool) async throws {
        try await TestApp.withApp(
            token: .researcher(groups: FrozenStudyExportTests.groups),
            grantorAuthority: FrozenStudyExportTests.live,
            repeatableReadDefault: true
        ) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let captured = try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let download = try await Self.download(study: study, app: app, bearer: bearer)
            let waiting = try await Self.queuedExport(study: study, app: app, bearer: bearer)
            // A retraction outside the capture changes nothing.
            let outside = try await StudyDataFixture.accept(fixture, on: app, sequence: 51, recordID: "concurrent-outside-capture")
            try await StudyDataFixture.retract(outside, fixture: fixture, on: app, sequence: 52)

            let release = AsyncStream<Void>.makeStream()
            defer { release.continuation.finish() }
            let writer = await Self.openWriter(fixture, withdraws: withdraws, until: release.stream, on: app)

            var segments = download.body.makeAsyncIterator()
            #expect(try await segments.next()?.count == 512)
            let status = try await AuthContext.$current.withValue(StudyExportOmissionCountTests.downloadResearcher) {
                try await app.grove[StudyService.self].studyExportManifest(studyID: study, id: waiting)
            }
            #expect(status.preparation == .queued)

            release.continuation.finish()
            try await writer.value
            if !withdraws {
                try await StudyDataFixture.retract(captured, fixture: fixture, on: app, sequence: 53)
            }
            await #expect {
                _ = try await segments.next()
            } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
        }
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["TROVE_TEST_POSTGRES_PORT"] != nil, "Requires a disposable PostgreSQL database"),
        arguments: ["", "/records", "/download"]
    )
    func aRequestWaitsForAnUncapturedRetractionUnderReadCommitted(part: String) async throws {
        try await TestApp.withApp(
            token: .researcher(groups: FrozenStudyExportTests.groups),
            grantorAuthority: FrozenStudyExportTests.live,
            repeatableReadDefault: true,
            postgresConnectionsPerEventLoop: 3
        ) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let id = try await Self.readyExport(study: study, app: app, bearer: bearer)
            let outside = try await StudyDataFixture.accept(fixture, on: app, sequence: 51, recordID: "fresh-download-outside-capture")
            try await Self.holdUncapturedRetraction(on: #require(app.db as? any SQLDatabase))

            let (retracting, reading) = try await app.db.transaction { database in
                let sql = try #require(database as? any SQLDatabase)
                try await sql.raw("SELECT pg_advisory_xact_lock(584231)").run()
                let retracting = Task { try await StudyDataFixture.retract(outside, fixture: fixture, on: app, sequence: 52) }
                var reading: Task<TestingHTTPResponse, any Error>?
                do {
                    try await Self.waitForLockChain(on: sql)
                    let task = Task {
                        try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(study)/exports/\(id)\(part)") { $0.bearerAuth(bearer) }
                    }
                    reading = task
                    // The request has pinned its early reads and now waits on the retraction's participant lock.
                    try await Self.waitForLockChain(on: sql, depth: 2)
                    return (retracting, task)
                } catch {
                    retracting.cancel()
                    reading?.cancel()
                    throw error
                }
            }
            _ = try await retracting.value
            #expect(try await reading.value.status == .ok)
        }
    }

    /// The lock on the index table stops publication while it writes the index. The participant's changes commit meanwhile.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TROVE_TEST_POSTGRES_PORT"] != nil, "Requires a disposable PostgreSQL database"))
    func publicationWritesItsIndexWithoutBlockingUploads() async throws {
        try await TestApp.withApp(
            token: .researcher(groups: FrozenStudyExportTests.groups),
            grantorAuthority: FrozenStudyExportTests.live,
            postgresConnectionsPerEventLoop: 3
        ) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let captured = try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let path = try await FrozenTaskExportTests.create(study, app: app, bearer: #require(bearer))
            let publishing = try await app.db.transaction { database in
                let sql = try #require(database as? any SQLDatabase)
                try await sql.raw("LOCK TABLE study_export_file_members IN SHARE MODE").run()
                let publishing = Task {
                    try await app.sendRequest(.POST, path + "/execution?background=false") { $0.bearerAuth(bearer) }
                }
                do {
                    try await Self.waitForLockChain(on: sql)
                    try await StudyDataFixture.accept(fixture, on: app, sequence: 51, recordID: "during-publication")
                    try await StudyDataFixture.retract(captured, fixture: fixture, on: app, sequence: 52)
                    return publishing
                } catch {
                    publishing.cancel()
                    throw error
                }
            }
            #expect(try await publishing.value.status == .forbidden)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT id FROM study_export_files").all().isEmpty)
            #expect(try await sql.raw("SELECT job_id FROM study_export_file_members").all().isEmpty)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE action = 'study.export.executed'").all().isEmpty)
        }
    }
}
