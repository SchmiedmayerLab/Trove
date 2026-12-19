// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import SQLKit
import Testing
@testable import TroveServer
import Vapor


struct TaskHistoryIntegrityTests {
    private static let researcher = AuthContext(
        issuer: TestApp.researcherIssuer,
        subject: "researcher-test-user",
        email: "test@example.test",
        roles: [TestApp.researcherRole],
        groups: ["/Test Group/researcher", "/Test Group/data-reader"],
        researcherRole: TestApp.researcherRole,
        participantRole: TestApp.participantRole
    )

    @Test
    func directWritesRetainInvalidationsAndRejectCompetingOutcomes() async throws {
        try await TestApp.withApp { app, _ in
            try await TaskHistoryFixture.checkDirectWrites(on: app.db)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil, "Requires SQLite"))
    func sqliteHistoryUsesExplicitIdentityAndFreezesAssignmentColumns() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await TaskHistoryFixture.make(on: app.db)
            for table in ["task_occurrences", "task_sessions", "task_completions", "task_failures", "task_excusals"] {
                let row = try #require(try await fixture.sql.raw("""
                    SELECT wr FROM pragma_table_list WHERE schema = 'main' AND name = \(bind: table)
                    """)
                    .first())
                #expect(try row.decode(column: "wr", as: Int.self) == 1)
            }
            let task = try await fixture.insertTask(version: 1, withSession: false)
            await #expect {
                try await fixture.sql.raw("DELETE FROM task_occurrences WHERE id = \(bind: task.id)").run()
            } throws: { ($0 as? SQLiteError)?.message == "Task assignment must be retained" }
            // Rolling back the invalidation guards leaves the original assignment protected.
            try await ProtectTaskHistory().revert(on: app.db)
            await #expect {
                try await fixture.sql.raw("DELETE FROM enrollments WHERE id = \(bind: fixture.enrollment)").run()
            } throws: { ($0 as? SQLiteError)?.message == "Task assignment must be retained" }
            let retained = try #require(try await fixture.sql.raw("SELECT id FROM task_occurrences WHERE id = \(bind: task.id)").first())
            #expect(try retained.decode(column: "id", as: String.self) == task.id)
            for column in ["id", "enrollment_id", "publication_id", "due_at", "cutoff_at", "assigned_version", "assigned_at", "projection"] {
                await #expect {
                    try await fixture.sql.raw("""
                        UPDATE task_occurrences SET \(ident: column) = \(ident: column) WHERE id = \(bind: task.id)
                        """)
                        .run()
                } throws: { ($0 as? SQLiteError)?.message == "Task assignment is immutable" }
            }
        }
    }

    @Test(
        .enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires an isolated PostgreSQL test database"),
        arguments: TaskHistoryFixture.Outcome.allCases
    )
    func postgresGuardInstallationRequiresEmptyReceipts(outcome: TaskHistoryFixture.Outcome) async throws {
        try await TestApp.withApp { app, _ in
            // This fresh fixture starts with empty guards. Revert before seeding earlier-schema evidence.
            try await ProtectTaskHistory().revert(on: app.db)
            let fixture = try await TaskHistoryFixture.make(on: app.db)
            let task = try await fixture.insertTask(version: 1)
            try await task.insert(outcome, on: fixture.sql)
            await #expect {
                try await ProtectTaskHistory().prepare(on: app.db)
            } throws: { ($0 as? TroveServer.ServerError)?.detail == "Task outcome guards require empty receipt tables" }
            let row = try #require(try await fixture.sql.raw("""
                SELECT to_regclass('public.task_outcome_claims') IS NULL AS missing
                """)
                .first())
            #expect(try row.decode(column: "missing", as: Bool.self))
            #expect(try await task.outcomeCount(on: fixture.sql) == 1)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires an isolated PostgreSQL test database"))
    func postgresGuardRevertRetainsPopulatedClaims() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await TaskHistoryFixture.make(on: app.db)
            let task = try await fixture.insertTask(version: 1)
            try await task.insert(.failure, on: fixture.sql)
            await #expect {
                try await ProtectTaskHistory().revert(on: app.db)
            } throws: { ($0 as? TroveServer.ServerError)?.detail == "Task outcome claims must be retained" }
            let claim = try await fixture.sql.raw("SELECT task_id FROM task_outcome_claims WHERE task_id = \(bind: task.id)").first()
            #expect(claim != nil)
            await #expect {
                try await task.insert(.excusal, on: fixture.sql)
            } throws: { TaskHistoryFixture.isOutcomeConflict($0) }
            #expect(try await task.outcomeCount(on: fixture.sql) == 1)
        }
    }

    @Test
    func guardRevertRetainsInvalidations() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await TaskHistoryFixture.make(on: app.db)
            let task = try await fixture.insertTask(version: 1, withSession: false)
            try await fixture.sql.raw("""
                UPDATE task_occurrences SET invalidated_at = CURRENT_TIMESTAMP WHERE id = \(bind: task.id)
                """)
                .run()
            await #expect {
                try await ProtectTaskHistory().revert(on: app.db)
            } throws: { ($0 as? TroveServer.ServerError)?.detail == "Task invalidation must be retained" }
            await #expect {
                try await fixture.sql.raw("UPDATE task_occurrences SET invalidated_at = NULL WHERE id = \(bind: task.id)").run()
            } throws: { TaskHistoryFixture.isInvalidationConflict($0) }
        }
    }

    @Test(
        .enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil, "Requires SQLite"),
        arguments: TaskHistoryFixture.Outcome.allCases
    )
    func sqliteGuardRevertRetainsReceipts(outcome: TaskHistoryFixture.Outcome) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await TaskHistoryFixture.make(on: app.db)
            let task = try await fixture.insertTask(version: 1)
            try await task.insert(outcome, on: fixture.sql)
            await #expect {
                try await ProtectTaskHistory().revert(on: app.db)
            } throws: { ($0 as? TroveServer.ServerError)?.detail == "Task outcome history must be retained" }
            let competitor: TaskHistoryFixture.Outcome = outcome == .failure ? .excusal : .failure
            await #expect {
                try await task.insert(competitor, on: fixture.sql)
            } throws: { TaskHistoryFixture.isOutcomeConflict($0) }
            #expect(try await task.outcomeCount(on: fixture.sql) == 1)
        }
    }

    @Test
    func tableRevertsRetainAssignmentsAndSessions() async throws {
        try await TestApp.withApp { app, _ in
            try await ProtectTaskHistory().revert(on: app.db)
            let fixture = try await TaskHistoryFixture.make(on: app.db)
            let task = try await fixture.insertTask(version: 1)
            await #expect {
                try await CreateTaskCompletions().revert(on: app.db)
            } throws: { ($0 as? TroveServer.ServerError)?.detail == "Task outcome history must be retained" }
            await #expect {
                try await CreateTaskOccurrences().revert(on: app.db)
            } throws: { ($0 as? TroveServer.ServerError)?.detail == "Task history must be retained" }
            let session = try #require(try await fixture.sql.raw("SELECT task_id FROM task_sessions WHERE id = \(bind: task.session)").first())
            #expect(try session.decode(column: "task_id", as: String.self) == task.id)
            #expect(try await task.outcomeCount(on: fixture.sql) == 0)
        }
    }

    @Test(arguments: [TaskHistoryFixture.Outcome.completion, .failure])
    func receiptRequiresTheExactTaskSessionPair(outcome: TaskHistoryFixture.Outcome) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await TaskHistoryFixture.make(on: app.db)
            let task = try await fixture.insertTask(version: 1)
            let other = try await fixture.insertTask(version: 2)
            let mismatched = TaskHistoryFixture.Task(id: task.id, session: other.session, artifact: task.artifact)
            await #expect {
                try await mismatched.insert(outcome, on: fixture.sql)
            } throws: { error in
                if let postgres = (error as? PSQLError)?.serverInfo {
                    return postgres[.sqlState] == "23503"
                }
                return (error as? SQLiteError)?.message == "FOREIGN KEY constraint failed"
            }
            #expect(try await task.outcomeCount(on: fixture.sql) == 0)
            #expect(try await other.outcomeCount(on: fixture.sql) == 0)
            try await task.insert(outcome, on: fixture.sql)
            #expect(try await task.outcomeCount(on: fixture.sql) == 1)
        }
    }

    @Test
    func assignmentAndDifferentOccurrenceOutcomeCannotShareAPageVersion() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await TaskHistoryFixture.make(on: app.db)
            let task = try await fixture.insertTask(version: 1)
            _ = try await fixture.insertTask(version: 2, withSession: false)
            try await task.insert(.failure, on: fixture.sql, version: 2)
            await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                await #expect {
                    try await app.grove[ConsentService.self].taskPage(enrollmentID: fixture.enrollment, cursor: nil, limit: 1)
                } throws: { ($0 as? TroveServer.ServerError)?.detail == "Task history repeats a change version" }
            }
            #expect(try await TaskCompletionFixture.count("task_sync_cursors", on: app) == 0)
        }
    }

    @Test
    func conflictingTaskHistoryFailsClosedOnRead() async throws {
        try await TestApp.withApp { app, _ in
            // Revert the empty guards before seeding conflicting receipts in this disposable database.
            try await ProtectTaskHistory().revert(on: app.db)
            let fixture = try await TaskHistoryFixture.make(on: app.db)
            let task = try await fixture.insertTask(version: 1)
            try await task.insert(.completion, on: fixture.sql)
            try await task.insert(.failure, on: fixture.sql)
            for table in ["task_completions", "task_failures"] {
                let row = try #require(try await fixture.sql.raw("""
                    SELECT receipt, version FROM \(ident: table) WHERE task_id = \(bind: task.id)
                    """)
                    .first())
                #expect(try row.decode(column: "receipt", as: String.self) == TaskHistoryFixture.receipt)
                #expect(try row.decode(column: "version", as: Int64.self) == 10)
            }
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                await #expect {
                    try await app.grove[ConsentService.self].taskPage(enrollmentID: fixture.enrollment, cursor: nil, limit: 1)
                } throws: { ($0 as? TroveServer.ServerError)?.detail == TaskOutcomeProjection.conflictingEvidence.detail }
            }
            try await AuthContext.$current.withValue(Self.researcher) {
                await #expect {
                    try await app.grove[StudyService.self].taskPage(studyID: fixture.study, after: nil, limit: 1)
                } throws: { ($0 as? TroveServer.ServerError)?.detail == TaskOutcomeProjection.conflictingEvidence.detail }
            }
        }
    }
}
