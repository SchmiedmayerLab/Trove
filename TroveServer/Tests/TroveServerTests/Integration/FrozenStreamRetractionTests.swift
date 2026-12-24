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
            try await service.downloadStudyExport(studyID: study, id: id)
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

    private static func waitForLockChain(on sql: any SQLDatabase, depth: Int = 1) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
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
        try #require(Bool(false), "Expected the download to wait for the participant writer")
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

    @Test(.enabled(if: ProcessInfo.processInfo.environment["TROVE_TEST_POSTGRES_PORT"] != nil, "Requires a disposable PostgreSQL database"))
    func segmentWaitsForTheParticipantWriterUnderReadCommitted() async throws {
        try await TestApp.withApp(
            token: .researcher(groups: FrozenStudyExportTests.groups),
            grantorAuthority: FrozenStudyExportTests.live,
            repeatableReadDefault: true
        ) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await StudyDataFixture.accept(fixture, on: app)
            let download = try await Self.download(study: fixture.studyIDs[0], app: app, bearer: bearer)
            let outside = try await StudyDataFixture.accept(fixture, on: app, sequence: 51, recordID: "concurrent-outside-capture")
            try await StudyDataFixture.retract(outside, fixture: fixture, on: app, sequence: 52)

            let segment = try await app.db.transaction { database in
                let sql = try #require(database as? any SQLDatabase)
                // Hold the same owner write lock as clinical acceptance until the segment has read its receipt and is waiting.
                _ = try await ConsentRepository(database: database).lockParticipant(id: fixture.source.participantID, on: database)
                let pull = Task {
                    var chunks = download.body.makeAsyncIterator()
                    return try await chunks.next()?.count
                }
                do {
                    try await Self.waitForLockChain(on: sql)
                    return pull
                } catch {
                    pull.cancel()
                    throw error
                }
            }
            #expect(try await segment.value == 512)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["TROVE_TEST_POSTGRES_PORT"] != nil, "Requires a disposable PostgreSQL database"))
    func freshDownloadWaitsForAnUncapturedRetractionUnderReadCommitted() async throws {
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

            let (retracting, downloading) = try await app.db.transaction { database in
                let sql = try #require(database as? any SQLDatabase)
                try await sql.raw("SELECT pg_advisory_xact_lock(584231)").run()
                let retracting = Task { try await StudyDataFixture.retract(outside, fixture: fixture, on: app, sequence: 52) }
                var downloading: Task<HTTPBody, any Error>?
                do {
                    try await Self.waitForLockChain(on: sql)
                    let task = Task {
                        try await AuthContext.$current.withValue(StudyExportOmissionCountTests.downloadResearcher) {
                            try await app.grove[StudyService.self].downloadStudyExport(studyID: study, id: id)
                        }
                    }
                    downloading = task
                    // The download has pinned its early reads and now waits on the retraction's participant lock.
                    try await Self.waitForLockChain(on: sql, depth: 2)
                    return (retracting, task)
                } catch {
                    retracting.cancel()
                    downloading?.cancel()
                    throw error
                }
            }
            _ = try await retracting.value
            var segments = try await downloading.value.makeAsyncIterator()
            #expect(try await segments.next()?.count == 512)
        }
    }
}
