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
import Testing
@testable import TroveServer


/// Abandoned export attempts leave the cleanup queue after their final deletion.
struct StudyExportCleanupTests {
    /// A released attempt of a new job, whose objects the sweep deletes.
    static func abandonAttempt(on database: any Database, sql: any SQLDatabase) async throws -> StudyExportExecution.Lease {
        let execution = StudyExportExecution(sql: sql)
        let attempt = try #require(try await execution.claim(try await StudyExportExecutionTests.createJob(on: database, sql: sql)))
        try await execution.release(attempt)
        return attempt
    }

    /// Moves a queued attempt's cleanup time into the past, as if its delay had passed.
    static func makeDue(_ lease: StudyExportExecution.Lease, on sql: any SQLDatabase) async throws {
        let past: SQLQueryString = sql.dialect.name == "sqlite"
            ? "\(StudyExportExecution.sqliteClock) - 1.0 / 24.0" : "\(StudyExportExecution.postgresClock) - interval '1 hour'"
        try await sql.raw("""
            UPDATE study_export_attempts SET cleanup_after = \(past)
            WHERE job_id = \(bind: lease.jobID) AND attempt_id = \(bind: lease.attemptID) AND cleanup_after IS NOT NULL
            """)
            .run()
    }

    /// Whether the attempt's objects were deleted and whether it is still in the cleanup queue.
    static func attemptState(_ lease: StudyExportExecution.Lease, on sql: any SQLDatabase) async throws -> (deleted: Bool, queued: Bool) {
        let row = try #require(try await sql.raw("""
            SELECT CASE WHEN last_deleted_at IS NULL THEN 0 ELSE 1 END AS deleted,
                CASE WHEN cleanup_after IS NULL THEN 0 ELSE 1 END AS queued
            FROM study_export_attempts
            WHERE job_id = \(bind: lease.jobID) AND attempt_id = \(bind: lease.attemptID)
            """)
            .first())
        return (try row.decode(column: "deleted", as: Int.self) == 1, try row.decode(column: "queued", as: Int.self) == 1)
    }

    @Test
    func sweptAttemptIsDeletedOnceMoreAndThenRetired() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let execution = StudyExportExecution(sql: sql)
            let retired = try await Self.abandonAttempt(on: app.db, sql: sql)
            var swept: [String] = []
            func sweep(limit: Int = 100, failing: Bool = false) async throws -> ArtifactCleanupReport {
                try await StudyExportExecution.cleanup(on: app.db, limit: limit) { prefix in
                    if failing { throw ServerError.internalServerError("Synthetic deletion failure") }
                    swept.append(prefix)
                }
            }
            // A failed deletion stays claimed for an hour.
            #expect(try await sweep(failing: true).failed == 1)
            #expect(try await sweep().deleted == 0)
            try await Self.makeDue(retired, on: sql)
            #expect(try await sweep().deleted == 1)
            let first = try await Self.attemptState(retired, on: sql)
            #expect(first.deleted && first.queued)
            // The first deletion schedules the final one; nothing claims the attempt before it is due.
            #expect(try await sweep().deleted == 0)
            #expect(try await execution.finishCleanup(retired) == false)
            try await Self.makeDue(retired, on: sql)
            #expect(try await sweep().deleted == 1)
            let final = try await Self.attemptState(retired, on: sql)
            #expect(final.deleted && !final.queued)
            #expect(try await execution.finishCleanup(retired) == false)
            try await Self.makeDue(retired, on: sql)
            #expect(try await sweep().deleted == 0)
            // Retired attempts take no place in the batch of a later abandoned attempt.
            let later = try await Self.abandonAttempt(on: app.db, sql: sql)
            #expect(try await sweep(limit: 1).deleted == 1)
            #expect(swept.last == StudyExportArchiveStorage.Scope(jobID: later.jobID, attemptID: later.attemptID).prefix + "/")
            #expect(swept.count == 3)
        }
    }
}
