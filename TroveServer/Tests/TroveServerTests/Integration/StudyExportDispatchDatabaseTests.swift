// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


struct StudyExportDispatchDatabaseTests {
    private static let scheduled = Date(timeIntervalSince1970: 1_800_000_000)

    static func insert(_ job: UUID, on sql: any SQLDatabase, scheduled: Date = StudyExportDispatchDatabaseTests.scheduled) async throws {
        try await sql.raw("""
            INSERT INTO study_export_dispatch (job_id, requester_issuer, requester_subject, not_before)
            VALUES (\(bind: job), \(bind: TestApp.issuer), 'synthetic-requester', \(bind: scheduled))
            """)
            .run()
    }

    static func expectReschedule(_ job: UUID, on sql: any SQLDatabase) async throws {
        let initialRow = try await sql.raw("""
            SELECT denied, dispatch_version FROM study_export_dispatch WHERE job_id = \(bind: job) AND not_before = \(bind: scheduled)
            """)
            .first()
        let initial = try #require(initialRow)
        #expect(try initial.decode(column: "denied", as: Bool.self) == false)
        #expect(try initial.decode(column: "dispatch_version", as: Int64.self) == 1)

        // Requeue in the same scheduling round while advancing the CAS version.
        let advanced = try await sql.raw("""
            UPDATE study_export_dispatch SET dispatch_version = dispatch_version + 1
            WHERE job_id = \(bind: job) AND dispatch_version = 1
            RETURNING dispatch_version
            """)
            .first()
        #expect(try #require(advanced).decode(column: "dispatch_version", as: Int64.self) == 2)

        let next = scheduled.addingTimeInterval(60)
        let stale = try await sql.raw("""
            UPDATE study_export_dispatch SET denied = true, not_before = \(bind: next), dispatch_version = dispatch_version + 1
            WHERE job_id = \(bind: job) AND dispatch_version = 1
            RETURNING dispatch_version
            """)
            .all()
        #expect(stale.isEmpty)

        let rescheduledRow = try await sql.raw("""
            UPDATE study_export_dispatch SET denied = true, not_before = \(bind: next), dispatch_version = dispatch_version + 1
            WHERE job_id = \(bind: job) AND dispatch_version = 2
            RETURNING denied, dispatch_version
            """)
            .first()
        let rescheduled = try #require(rescheduledRow)
        #expect(try rescheduled.decode(column: "denied", as: Bool.self))
        #expect(try rescheduled.decode(column: "dispatch_version", as: Int64.self) == 3)
        for value: SQLQueryString in ["0", "9223372036854775807 + 1"] {
            await #expect(throws: (any Error).self) {
                try await sql.raw("UPDATE study_export_dispatch SET dispatch_version = \(value) WHERE job_id = \(bind: job)").run()
            }
        }
        let dueRow = try await sql.raw("""
            SELECT job_id FROM study_export_dispatch WHERE denied = true AND not_before = \(bind: next) AND dispatch_version = 3
            """)
            .first()
        let row = try #require(dueRow)
        #expect(try row.decode(column: "job_id", as: UUID.self) == job)
    }

    private static func expectRefused(_ candidate: StudyExportDispatch.Candidate, on database: any Database) async throws {
        try await database.transaction { transaction in
            let sql = try #require(transaction as? any SQLDatabase)
            try await StudyExportExecution.readCommitted(on: sql)
            guard case .refused = try await StudyExportDispatch(sql: sql).claim(candidate.jobID, for: candidate) else {
                throw ServerError.unexpectedError
            }
        }
    }

    private static func setLease(of job: UUID, to time: SQLQueryString, on sql: any SQLDatabase) async throws {
        try await sql.raw("UPDATE study_export_executions SET lease_expires_at = \(time) WHERE id = \(bind: job)").run()
    }

    static func waitForBlockedSession(on sql: any SQLDatabase) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline {
            let waiter = try await sql.raw("""
                SELECT 1 FROM pg_locks
                WHERE NOT granted AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
                LIMIT 1
                """)
                .first()
            if waiter != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("No session waited for the lock")
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires concurrent PostgreSQL transactions"))
    func failureWaitingOnClaimLeavesTheNewLeaseAndDispatchIntact() async throws {
        try await TestApp.withApp(repeatableReadDefault: true) { app, _ in
            let database = app.db
            let sql = try #require(database as? any SQLDatabase)
            let job = try await StudyExportExecutionTests.createJob(on: database, sql: sql)
            try await Self.insert(job, on: sql, scheduled: .now)
            let dispatch = StudyExportDispatch(sql: sql)
            let candidate = try #require(try await dispatch.next())
            let (lease, failure) = try await database.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                guard case .started(let lease) = try await StudyExportDispatch(sql: sql).claim(job, for: candidate) else {
                    throw ServerError.unexpectedError
                }
                // Start with a statement snapshot that cannot see the uncommitted lease.
                let failure = Task {
                    try await StudyExportDispatch.recordFailure(toStart: candidate, denied: true, on: database)
                }
                try await Self.waitForBlockedSession(on: sql)
                return (lease, failure)
            }
            try await failure.value
            #expect(try await dispatch.preparation(for: job) == .preparing)
            try await StudyExportExecution(sql: sql).release(lease)
            let unchanged = try #require(try await dispatch.next())
            #expect(unchanged.jobID == job && unchanged.version == candidate.version)
        }
    }

    /// The search still sees the old expiry. Whoever acts on it reads the lease again once the renewal has committed.
    @Test(
        .enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires concurrent PostgreSQL transactions"),
        arguments: [false, true]
    )
    func uncommittedRenewalKeepsItsLeaseAndDispatch(claims: Bool) async throws {
        try await TestApp.withApp(repeatableReadDefault: true) { app, _ in
            let database = app.db
            let sql = try #require(database as? any SQLDatabase)
            let job = try await StudyExportExecutionTests.createJob(on: database, sql: sql)
            try await Self.insert(job, on: sql, scheduled: .now)
            let dispatch = StudyExportDispatch(sql: sql)
            let candidate = try #require(try await dispatch.next())
            let execution = StudyExportExecution(sql: sql)
            let lease = try #require(try await execution.claim(job))
            try await Self.setLease(of: job, to: "clock_timestamp() - interval '1 second'", on: sql)

            let failure = try await database.transaction { transaction in
                let transactionSQL = try #require(transaction as? any SQLDatabase)
                // The lease as after a renewal just before its deadline that has not committed yet.
                try await Self.setLease(of: job, to: "clock_timestamp() + interval '5 minutes'", on: transactionSQL)
                try #require(try await dispatch.next()?.jobID == job)
                let failure = Task {
                    if claims {
                        try await Self.expectRefused(candidate, on: database)
                    } else {
                        try await StudyExportDispatch.recordFailure(toStart: candidate, denied: true, on: database)
                    }
                }
                try await Self.waitForBlockedSession(on: transactionSQL)
                return failure
            }
            try await failure.value
            #expect(try await dispatch.preparation(for: job) == .preparing)
            try await execution.release(lease)
            let unchanged = try #require(try await dispatch.next())
            #expect(unchanged.jobID == job && unchanged.version == candidate.version)
        }
    }

    /// Otherwise a claim that waited for another worker could set a wait that has already passed.
    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires concurrent PostgreSQL transactions"))
    func theWaitStartsOnceTheFailureHasItsLocks() async throws {
        try await TestApp.withApp { app, _ in
            let database = app.db
            let sql = try #require(database as? any SQLDatabase)
            let job = try await StudyExportExecutionTests.createJob(on: database, sql: sql)
            try await Self.insert(job, on: sql, scheduled: .now)
            let candidate = try #require(try await StudyExportDispatch(sql: sql).next())
            try #require(try await StudyExportExecution(sql: sql).claim(job) != nil)
            try await Self.setLease(of: job, to: "clock_timestamp() - interval '1 second'", on: sql)

            let (blocked, claim) = try await database.transaction { transaction in
                let transactionSQL = try #require(transaction as? any SQLDatabase)
                try await transactionSQL.raw("SELECT id FROM study_export_executions WHERE id = \(bind: job) FOR UPDATE").run()
                let claim = Task { try await Self.expectRefused(candidate, on: database) }
                try await Self.waitForBlockedSession(on: transactionSQL)
                return (Date(), claim)
            }
            try await claim.value
            let row = try #require(try await sql.raw("SELECT not_before FROM study_export_dispatch WHERE job_id = \(bind: job)").first())
            // The database keeps microseconds.
            #expect(try row.decode(column: "not_before", as: Date.self) >= blocked.addingTimeInterval(29.999))
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil, "Requires an isolated SQLite test database"))
    func sqliteDispatchRetainsIdentityAndAllowsReschedule() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let job = try await StudyExportExecutionTests.createJob(on: app.db, sql: sql)
            try await Self.insert(job, on: sql)
            try await Self.expectReschedule(job, on: sql)
            for statement: SQLQueryString in [
                "UPDATE study_export_dispatch SET job_id = \(bind: UUID()) WHERE job_id = \(bind: job)",
                "UPDATE study_export_dispatch SET requester_issuer = 'other' WHERE job_id = \(bind: job)",
                "UPDATE study_export_dispatch SET requester_subject = 'other' WHERE job_id = \(bind: job)",
                "UPDATE study_export_dispatch SET requester_client_id = 'other' WHERE job_id = \(bind: job)",
                "DELETE FROM study_export_dispatch WHERE job_id = \(bind: job)"
            ] {
                await #expect(throws: (any Error).self) {
                    try await sql.raw(statement).run()
                }
            }
            await #expect(throws: (any Error).self) {
                try await Self.insert(UUID(), on: sql)
            }
            for statement: SQLQueryString in [
                """
                INSERT OR REPLACE INTO study_export_dispatch (job_id, requester_issuer, requester_subject, not_before)
                VALUES (\(bind: job), 'other', 'other', \(bind: Self.scheduled)) RETURNING job_id
                """,
                """
                INSERT INTO study_export_dispatch (job_id, requester_issuer, requester_subject, not_before)
                VALUES (\(bind: job), 'other', 'other', \(bind: Self.scheduled)) ON CONFLICT (job_id) DO NOTHING RETURNING job_id
                """
            ] {
                #expect(try await sql.raw(statement).all().isEmpty)
            }
            let row = try #require(try await sql.raw("SELECT * FROM study_export_dispatch WHERE job_id = \(bind: job)").first())
            #expect(try row.decode(column: "requester_issuer", as: String.self) == TestApp.issuer)
            #expect(try row.decode(column: "requester_subject", as: String.self) == "synthetic-requester")
            #expect(try row.decode(column: "requester_client_id", as: String?.self) == nil)
        }
    }
}
