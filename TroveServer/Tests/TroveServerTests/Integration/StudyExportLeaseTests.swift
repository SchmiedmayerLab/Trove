// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Synchronization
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
        try await StudyExportDispatchDatabaseTests.insertDue(job, on: sql)
        return (job, sql)
    }

    private static func claim(
        _ job: UUID, for candidate: StudyExportDispatch.Candidate?, on app: Application
    ) async throws -> StudyExportDispatch.Claim {
        try await app.db.transaction { database in
            try await StudyExportDispatch(sql: #require(database as? any SQLDatabase)).claim(job, for: candidate)
        }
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
                try await StudyExportDispatch.recordFailure(of: lease, denied: false, on: app.db)
            }
            // A released attempt without its wait would be due again at once.
            #expect(try await StudyExportExecution(sql: sql).holds(lease))
        }
    }

    /// A worker that stops with its process records nothing. Whoever finds its expired lease counts the attempt: the export worker,
    /// one that selected the request before the attempt started, or one that could not start.
    @Test
    func anAbandonedAttemptCountsAsAFailure() async throws {
        try await TestApp.withApp { app, _ in
            let (job, sql) = try await Self.queuedJob(on: app)
            let dispatch = StudyExportDispatch(sql: sql)
            for (count, wait) in [(Int64(1), 30.0), (2, 60), (3, 120)] {
                let selected = try #require(try await dispatch.next())
                let lease = try #require(try await StudyExportExecution(sql: sql).claim(job))
                try await Self.setLease(of: job, to: -1, on: sql)
                switch count {
                case 1:
                    try? await StudyExportDispatchTests.worker(app).tick()
                case 2:
                    guard case .refused = try await Self.claim(job, for: selected, on: app) else {
                        Issue.record("The worker must wait after an abandoned attempt")
                        return
                    }
                default:
                    try await StudyExportDispatch.recordFailure(toStart: selected, denied: true, on: app.db)
                }
                #expect(try await Self.failures(of: job, on: sql) == .init(count: count, denied: false, version: count + 1))
                #expect(try await StudyExportExecution(sql: sql).release(lease) == false)
                let remaining = try await StudyExportDispatchDatabaseTests.remainingWait(of: job, on: sql)
                #expect(remaining > wait - 25 && remaining <= wait)
                try await StudyExportDispatchDatabaseTests.makeDue(job, on: sql)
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
            guard case .started(let successor) = try await Self.claim(job, for: nil, on: app) else {
                Issue.record("The request of a researcher must start the next attempt")
                return
            }
            let taken = Failures(count: 1, denied: false, version: candidate.version + 1)
            #expect(try await Self.failures(of: job, on: sql) == taken)

            for holds in [true, false] {
                #expect(try await execution.renew(late) == false)
                #expect(try await execution.release(late) == false)
                try await StudyExportDispatch.recordFailure(of: late, denied: true, on: app.db)
                try await StudyExportDispatch.recordFailure(toStart: candidate, denied: true, on: app.db)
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

    /// At its last check of access, publication has its locks and has written and sealed the index. The lease is still renewed and
    /// visible to other workers, also when the database defaults to repeatable reads.
    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires concurrent PostgreSQL transactions"))
    func theHeartbeatContinuesUntilPublicationCommits() async throws {
        let gate = ExportGate()
        try await TestApp.withApp(grantorAuthority: gate.authority(), repeatableReadDefault: true) { app, _ in
            let (study, id) = try await Self.captured(on: app)
            let service = app.grove[StudyService.self]
            let sql = try #require(app.db as? any SQLDatabase)
            try await StudyExportDispatchDatabaseTests.insertDue(id, on: sql)
            let ticks = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            defer { ticks.continuation.finish() }
            let export = try await gate.hold({
                try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                    try await StudyService.$renderTransactionEnds.withValue({ await gate.arm() }) {
                        try await service.executeStudyExport(studyID: study, id: id, waitForHeartbeat: {
                            var iterator = ticks.stream.makeAsyncIterator()
                            _ = await iterator.next()
                        })
                    }
                }
            }, while: {
                for _ in 0..<2 {
                    #expect(try await StudyExportDispatchTests.leaseAdvances(for: id, tick: ticks.continuation, on: sql))
                }
                let candidate = try await StudyExportDispatch(sql: sql).next()
                #expect(candidate == nil)
                #expect(try await StudyExportDispatch(sql: sql).preparation(for: id) == .preparing)
            })
            #expect(try export.get().status == .ready)
        }
    }

    /// The heartbeat then leaves its connection to other exports and tries again at its next turn.
    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires concurrent PostgreSQL transactions"))
    func theHeartbeatSkipsALockedExecution() async throws {
        try await TestApp.withApp { app, _ in
            let (job, sql) = try await Self.queuedJob(on: app)
            let (other, _) = try await Self.queuedJob(on: app)
            let lease = try #require(try await StudyExportExecution(sql: sql).claim(job))
            let otherLease = try #require(try await StudyExportExecution(sql: sql).claim(other))
            let service = app.grove[StudyService.self]
            try await app.db.transaction { transaction in
                let locking = StudyExportExecution(sql: try #require(transaction as? any SQLDatabase))
                #expect(try await locking.expire(job) == false)
                let turns = Mutex(0)
                await #expect(throws: CancellationError.self) {
                    try await service.maintainExportLease(lease) {
                        let turn = turns.withLock { $0 += 1; return $0 }
                        if turn == 3 { throw CancellationError() }
                    }
                }
                #expect(try await service.exportLeaseHeartbeat.renew(otherLease))
            }
        }
    }
}


extension StudyExportLeaseTests {
    /// A researcher can prepare an export at once although it is queued. The worker then waits like after its own failure.
    @Test
    func aFailedRequestCountsForItsQueuedExport() async throws {
        try await TestApp.withApp(grantorAuthority: FrozenStudyExportTests.live) { app, _ in
            let (study, id) = try await Self.captured(on: app)
            let sql = try #require(app.db as? any SQLDatabase)
            try await StudyExportDispatchDatabaseTests.insertDue(id, on: sql)
            let service = app.grove[StudyService.self]
            await #expect(throws: ServerError.self) {
                try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                    try await StudyService.$renderTransactionEnds.withValue({ throw ServerError.forbidden }) {
                        try await service.executeStudyExport(studyID: study, id: id)
                    }
                }
            }
            // The refusal of another researcher does not block the request of its requester.
            #expect(try await Self.failures(of: id, on: sql) == .init(count: 1, denied: false, version: 2))
            let remaining = try await StudyExportDispatchDatabaseTests.remainingWait(of: id, on: sql)
            #expect(remaining > 0 && remaining <= 30)
        }
    }

    @Test
    func aGateOpensWhenOneOfItsCallersFails() async throws {
        let gate = ExportGate()
        await gate.arm(2)
        let failing: @Sendable () async throws -> Void = { throw ServerError.forbidden }
        await #expect(throws: ServerError.self) {
            _ = try await gate.hold({
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await gate.openingOnFailure { await gate.pass() } }
                    group.addTask { try await gate.openingOnFailure(failing) }
                    try await group.waitForAll()
                }
            }, while: {
                Issue.record("The gate was not reached")
            })
        }
    }

    /// The request ends the expired attempt and counts it as its own first failure.
    @Test(arguments: [false, true])
    func aRequestCountsTheExpiredAttemptItMeets(isDeniedRetry: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let job = try await StudyExportExecutionTests.createJob(on: app.db, sql: sql)
            let requester = FrozenTaskExportTests.exportActor()
            if isDeniedRetry {
                try #require(try await StudyExportDispatch(sql: sql).enqueue(job, by: requester))
                try await sql.raw("UPDATE study_export_dispatch SET denied = TRUE, failures = 3 WHERE job_id = \(bind: job)").run()
            }
            let lease = try #require(try await StudyExportExecution(sql: sql).claim(job))
            try await Self.setLease(of: job, to: -1, on: sql)
            let wasQueued = try await app.db.transaction { database in
                try await StudyExportDispatch(sql: #require(database as? any SQLDatabase)).enqueue(job, by: requester)
            }
            #expect(wasQueued)
            #expect(try await Self.failures(of: job, on: sql) == .init(count: 1, denied: false, version: isDeniedRetry ? 3 : 2))
            let remaining = try await StudyExportDispatchDatabaseTests.remainingWait(of: job, on: sql)
            #expect(remaining > 0 && remaining <= 30)
            #expect(try await StudyExportExecution(sql: sql).release(lease) == false)
        }
    }
}
