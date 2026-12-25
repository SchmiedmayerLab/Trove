// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


/// The lease of an attempt lasts until its publication commits, and only the attempt that holds it can change its state.
@Suite(.timeLimit(.minutes(5)))
struct StudyExportLeaseTests {
    private struct Failures: Equatable {
        let count: Int64
        let denied: Bool
        let version: Int64
    }

    private static func failures(of job: UUID, on sql: any SQLDatabase) async throws -> Failures {
        let row = try await sql.raw("SELECT failures, denied, dispatch_version FROM study_export_dispatch WHERE job_id = \(bind: job)").first()
        return try .init(
            count: #require(row).decode(column: "failures"),
            denied: #require(row).decode(column: "denied"),
            version: #require(row).decode(column: "dispatch_version")
        )
    }

    /// Moves the end of the lease to `seconds` from now on the database's clock.
    private static func setLease(of job: UUID, to seconds: Int, on sql: any SQLDatabase) async throws {
        try await sql.raw("UPDATE study_export_executions SET lease_expires_at = \(databaseTime(in: seconds, on: sql)) WHERE id = \(bind: job)").run()
    }

    private static func databaseTime(in seconds: Int, on sql: any SQLDatabase) -> SQLQueryString {
        sql.dialect.name == "sqlite"
            ? "\(StudyExportExecution.sqliteClock) + \(literal: seconds) / 86400.0"
            : "\(StudyExportExecution.postgresClock) + make_interval(secs => \(literal: seconds))"
    }

    private static func queuedJob(on app: Application) async throws -> (id: UUID, sql: any SQLDatabase) {
        let sql = try #require(app.db as? any SQLDatabase)
        let job = try await StudyExportExecutionTests.createJob(on: app.db, sql: sql)
        try await StudyExportDispatchDatabaseTests.insert(job, on: sql, scheduled: .now)
        return (job, sql)
    }

    private static func captured(on app: Application) async throws -> (study: UUID, id: UUID) {
        let fixture = try await ClinicalEventStoreTests.prepare(on: app)
        try await StudyDataFixture.accept(fixture, on: app)
        let study = fixture.studyIDs[0]
        let id = try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
            let service = app.grove[StudyService.self]
            let request = Components.Schemas.FrozenExportRequest(requestId: UUID().uuidString, versions: .current)
            return try await service.createStudyExport(studyID: study, input: request).id.requireId()
        }
        return (study, id)
    }

    @Test
    func aFailureThatCannotBeRecordedKeepsItsLease() async throws {
        try await TestApp.withApp { app, _ in
            let (job, sql) = try await Self.queuedJob(on: app)
            let candidate = try #require(try await StudyExportDispatch(sql: sql).next())
            let lease = try #require(try await StudyExportExecution(sql: sql).claim(job))
            if sql.dialect.name == "sqlite" {
                try await sql.raw("""
                    CREATE TRIGGER reject_failure BEFORE UPDATE ON study_export_dispatch
                    BEGIN SELECT RAISE(ABORT, 'Synthetic failure'); END
                    """)
                    .run()
            } else {
                try await sql.raw("""
                    CREATE TRIGGER reject_failure BEFORE UPDATE ON study_export_dispatch
                    FOR EACH ROW EXECUTE FUNCTION trove_reject_audit_mutation()
                    """)
                    .run()
            }
            await #expect(throws: (any Error).self) {
                try await StudyExportDispatch.recordFailure(candidate, denied: false, on: app.db, of: lease)
            }
            // A released attempt without its wait would be due again at once.
            #expect(try await StudyExportExecution(sql: sql).holds(lease))
        }
    }

    /// A worker that stops with its process records nothing. The next one counts the attempt and waits before it starts another.
    @Test
    func anAbandonedAttemptCountsAsAFailure() async throws {
        try await TestApp.withApp { app, _ in
            let (job, sql) = try await Self.queuedJob(on: app)
            let dispatch = StudyExportDispatch(sql: sql)
            let worker = try StudyExportDispatchTests.worker(app)
            for (count, wait) in [(Int64(1), 30.0), (2, 60), (3, 120)] {
                let lease = try #require(try await StudyExportExecution(sql: sql).claim(job))
                try await Self.setLease(of: job, to: -1, on: sql)
                try await worker.tick()
                #expect(try await Self.failures(of: job, on: sql) == .init(count: count, denied: false, version: count + 1))
                #expect(try await StudyExportExecution(sql: sql).release(lease) == false)
                #expect(try await dispatch.next(now: .now.addingTimeInterval(wait - 10)) == nil)
                #expect(try await dispatch.next(now: .now.addingTimeInterval(wait + 10)) != nil)
                try await sql.raw("UPDATE study_export_dispatch SET not_before = \(bind: Date()) WHERE job_id = \(bind: job)").run()
            }
        }
    }

    @Test
    func aLateWorkerCannotChangeTheStateOfItsSuccessor() async throws {
        try await TestApp.withApp { app, _ in
            let (job, sql) = try await Self.queuedJob(on: app)
            let candidate = try #require(try await StudyExportDispatch(sql: sql).next())
            let execution = StudyExportExecution(sql: sql)
            let late = try #require(try await execution.claim(job))
            try await Self.setLease(of: job, to: -1, on: sql)
            let successor = try await app.db.transaction { database in
                let transaction = try #require(database as? any SQLDatabase)
                try await StudyExportDispatch(sql: transaction).lockForForegroundClaim(job)
                return try #require(try await StudyExportExecution(sql: transaction).claim(job))
            }
            let taken = Failures(count: 1, denied: false, version: candidate.version + 1)
            #expect(try await Self.failures(of: job, on: sql) == taken)

            for holds in [true, false] {
                #expect(try await execution.renew(late) == false)
                #expect(try await execution.release(late) == false)
                try await StudyExportDispatch.recordFailure(candidate, denied: true, on: app.db, of: late)
                try await StudyExportDispatch.recordFailure(candidate, denied: true, on: app.db)
                #expect(try await execution.holds(successor) == holds)
                #expect(try await Self.failures(of: job, on: sql) == taken)
                try await execution.release(successor)
            }
        }
    }

    /// The heartbeat can find the published file before publication has returned to its attempt.
    @Test
    func theHeartbeatEndsQuietlyOnceItsAttemptIsPublished() async throws {
        try await TestApp.withApp { app, _ in
            let (job, sql) = try await Self.queuedJob(on: app)
            let lease = try #require(try await StudyExportExecution(sql: sql).claim(job))
            let service = app.grove[StudyService.self]
            await #expect(throws: ServerError.self) {
                try await service.maintainExportLease(.init(jobID: job, attemptID: UUID())) {}
            }
            try await StudyExportExecutionTests.sealEmpty(lease, on: app.db)
            try await service.maintainExportLease(lease) {}
        }
    }

    /// Nothing renews the lease from the check of the index to the commit, so publication starts that part with a full one.
    @Test
    func publicationRenewsTheLeaseBeforeItSealsTheFile() async throws {
        let storage = RecordingDownloadStorage()
        try await TestApp.withApp(storageProvider: storage, grantorAuthority: FrozenStudyExportTests.live) { app, _ in
            let (study, id) = try await Self.captured(on: app)
            let sql = try #require(app.db as? any SQLDatabase)
            await storage.beforeNextUpload { try await Self.setLease(of: id, to: 60, on: sql) }
            let ready = try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                try await app.grove[StudyService.self].executeStudyExport(studyID: study, id: id)
            }
            #expect(ready.status == .ready)
            let renewed = try await sql.raw("""
                SELECT id FROM study_export_executions WHERE id = \(bind: id) AND lease_expires_at > \(Self.databaseTime(in: 120, on: sql))
                """)
                .first()
            #expect(renewed != nil)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires concurrent PostgreSQL transactions"))
    func theHeartbeatContinuesWhilePublicationWaitsForTheStudy() async throws {
        try await TestApp.withApp(grantorAuthority: FrozenStudyExportTests.live) { app, _ in
            let (study, id) = try await Self.captured(on: app)
            let service = app.grove[StudyService.self]
            let ticks = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            defer { ticks.continuation.finish() }
            let export = try await app.db.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
                try await service.repository.lockStudy(id: study, on: transaction)
                let export = Task {
                    try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                        try await service.executeStudyExport(studyID: study, id: id, waitForHeartbeat: {
                            var iterator = ticks.stream.makeAsyncIterator()
                            _ = await iterator.next()
                        })
                    }
                }
                do {
                    try await StudyExportDispatchDatabaseTests.waitForBlockedSession(on: sql)
                    #expect(try await StudyExportDispatchTests.leaseAdvances(for: id, tick: ticks.continuation, on: sql))
                } catch {
                    export.cancel()
                    throw error
                }
                return export
            }
            #expect(try await export.value.status == .ready)
        }
    }

    /// Publication holds the execution from the insert of the file to the commit. The heartbeat then skips its renewals and
    /// leaves the connection to other exports.
    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires concurrent PostgreSQL transactions"))
    func theHeartbeatSkipsRenewalsWhilePublicationHoldsTheExecution() async throws {
        let gate = ExportGate()
        try await TestApp.withApp(grantorAuthority: gate.authority()) { app, _ in
            let (study, id) = try await Self.captured(on: app)
            let service = app.grove[StudyService.self]
            let (other, sql) = try await Self.queuedJob(on: app)
            let otherLease = try #require(try await StudyExportExecution(sql: sql).claim(other))
            let ticks = AsyncStream<Void>.makeStream()
            let waits = AsyncStream<Void>.makeStream()
            await gate.arm()
            let export = try await gate.hold({
                try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                    try await service.executeStudyExport(studyID: study, id: id, waitForHeartbeat: {
                        waits.continuation.yield()
                        var iterator = ticks.stream.makeAsyncIterator()
                        _ = await iterator.next()
                    })
                }
            }, while: {
                var waiting = waits.stream.makeAsyncIterator()
                _ = await waiting.next()
                for _ in 0..<2 {
                    ticks.continuation.yield()
                    // The heartbeat waits for its next turn, so the locked execution did not end it.
                    _ = await waiting.next()
                }
                #expect(try await service.exportLeaseHeartbeat.renew(otherLease))
            })
            #expect(try export.get().status == .ready)
        }
    }
}
