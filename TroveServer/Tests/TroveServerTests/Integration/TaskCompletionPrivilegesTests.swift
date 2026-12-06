// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires an isolated PostgreSQL test database"))
struct TaskCompletionPrivilegesTests {
    /// The task grants of `grant-runtime.sql`.
    private static func grantTasks(_ fixture: DatabaseRuntimePrivilegesTests.RuntimeFixture) async throws {
        try await fixture.admin.raw(
            "GRANT SELECT, INSERT ON public.task_sessions, public.task_completions, public.task_failures, public.task_excusals TO \(ident: fixture.role)"
        )
            .run()
        try await DatabaseRuntimePrivilegesTests.grantTaskOccurrences(role: fixture.role, on: fixture.admin)
    }

    private static func writeOutcome(
        _ outcome: TaskHistoryFixture.Outcome, task: TaskHistoryFixture.Task, on database: any Database
    ) async -> Result<Void, any Error> {
        await TaskCompletionFixture.attempt {
            try await database.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await task.insert(outcome, on: sql)
                // Hold the winning claim open while the other connection tries its insert.
                try await sql.raw("SELECT pg_sleep(0.1)").run()
            }
        }
    }

    @Test
    func productionTaskGrantsAreAccepted() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await Self.grantTasks(fixture)
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            let sql = try #require(fixture.database as? any SQLDatabase)
            for table in ["task_sessions", "task_completions", "task_failures", "task_excusals"] {
                await #expect(throws: (any Error).self) { try await sql.raw("DELETE FROM \(ident: table) WHERE false").run() }
                await #expect(throws: (any Error).self) { try await sql.raw("UPDATE \(ident: table) SET id = id WHERE false").run() }
            }
            await #expect(throws: (any Error).self) { try await sql.raw("UPDATE task_occurrences SET due_at = due_at WHERE false").run() }
        }
    }

    @Test
    func runtimeEnforcesTaskHistoryOnDirectWrites() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await Self.grantTasks(fixture)
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await TaskHistoryFixture.checkDirectWrites(on: fixture.database)
            let sql = try #require(fixture.database as? any SQLDatabase)
            await #expect {
                try await sql.raw("DELETE FROM task_outcome_claims WHERE false").run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
        }
    }

    @Test
    func runtimeCannotDeleteAnEnrollmentWithAnOpenOccurrence() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            let history = try await TaskHistoryFixture.make(on: fixture.database)
            let task = try await history.insertTask(version: 1, withSession: false)
            let delete: SQLQueryString = "DELETE FROM enrollments WHERE id = \(bind: history.enrollment)"
            // The runtime holds no enrollment delete privilege. The open occurrence also restricts the schema owner.
            await #expect {
                try await history.sql.raw(delete).run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            await #expect {
                try await fixture.admin.raw(delete).run()
            } throws: { error in
                let info = (error as? PSQLError)?.serverInfo
                let sqlState = info?[.sqlState]
                return (sqlState == "23001" || sqlState == "23503") && info?[.constraintName] == "task_occurrences_enrollment_id_fkey"
            }
            let row = try #require(try await history.sql.raw("""
                SELECT t.enrollment_id, t.invalidated_at FROM task_occurrences t JOIN enrollments e ON e.id = t.enrollment_id
                WHERE t.id = \(bind: task.id)
                """)
                .first())
            #expect(try row.decode(column: "enrollment_id", as: UUID.self) == history.enrollment)
            #expect(try row.decode(column: "invalidated_at", as: Date?.self) == nil)
        }
    }

    @Test
    func competingRuntimeTransactionsCommitOnlyOneTerminalOutcome() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await Self.grantTasks(fixture)
            let history = try await TaskHistoryFixture.make(on: fixture.database)
            let task = try await history.insertTask(version: 1)
            async let failure = Self.writeOutcome(.failure, task: task, on: fixture.database)
            async let excusal = Self.writeOutcome(.excusal, task: task, on: fixture.database)
            let attempts = await [failure, excusal]
            let errors = attempts.compactMap { result -> (any Error)? in
                guard case .failure(let error) = result else {
                    return nil
                }
                return error
            }
            let error = try #require(errors.count == 1 ? errors.first : nil)
            #expect(TaskHistoryFixture.isOutcomeConflict(error))
            #expect(try await task.outcomeCount(on: history.sql) == 1)
        }
    }

    @Test(arguments: [
        "UPDATE (due_at) ON public.task_occurrences", "UPDATE (publication_id) ON public.task_occurrences",
        "DELETE ON public.task_occurrences", "UPDATE ON public.task_sessions", "DELETE ON public.task_sessions",
        "UPDATE (receipt) ON public.task_completions", "DELETE ON public.task_completions", "TRUNCATE ON public.task_completions",
        "INSERT ON public.task_outcome_claims", "DELETE ON public.task_outcome_claims",
        "UPDATE ON public.task_failures", "DELETE ON public.task_failures", "UPDATE ON public.task_excusals", "DELETE ON public.task_excusals"
    ])
    func excessiveTaskPrivilegesAreRejected(grant: String) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await Self.grantTasks(fixture)
            try await fixture.admin.raw("GRANT \(unsafeRaw: grant) TO \(ident: fixture.role)").run()
            await #expect(throws: (any Error).self) { try await DatabaseRuntimePrivileges.validate(on: fixture.database) }
        }
    }
}
