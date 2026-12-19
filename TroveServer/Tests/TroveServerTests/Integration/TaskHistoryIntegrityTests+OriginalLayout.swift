// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentSQL
import SQLKit
import Testing
@testable import TroveServer


extension TaskHistoryIntegrityTests {
    // The #213 table builders from 0e693aba. A disposable database supplies the original parent tables and migration log.
    private static func createOriginalOccurrences(on transaction: any Database) async throws {
        try await transaction.schema("task_occurrences")
            .field("id", .string, .identifier(auto: false))
            .field("enrollment_id", .uuid, .required, .references("enrollments", "id", onDelete: .cascade))
            .field("publication_id", .uuid, .required, .references("published_studies", "id", onDelete: .restrict))
            .field("due_at", .datetime, .required)
            // The end of the performance window; NULL for an occurrence without a deadline.
            .field("cutoff_at", .datetime)
            .field("assigned_version", .int64, .required, .sql(unsafeRaw: "CHECK (assigned_version > 0)"))
            .field("invalidated_version", .int64, .sql(unsafeRaw: "CHECK (invalidated_version > assigned_version)"))
            // When the server recorded the assignment, and when it recorded its removal. A removal by an individual
            // version always records its time; an enrollment closure records the time without a version.
            .field("assigned_at", .datetime, .required)
            .field("invalidated_at", .datetime, .sql(unsafeRaw: "CHECK (invalidated_at IS NOT NULL OR invalidated_version IS NULL)"))
            .field("projection", .string, .required)
            .unique(on: "enrollment_id", "assigned_version")
            .unique(on: "enrollment_id", "invalidated_version")
            .create()
        let sql = try #require(transaction as? any SQLDatabase)
        try await sql.raw(
            "CREATE INDEX task_open_assignments ON task_occurrences(enrollment_id, assigned_version) WHERE invalidated_version IS NULL"
        )
        .run()
        try await sql.raw("CREATE INDEX task_assignment_window ON task_occurrences(enrollment_id, due_at, id)").run()
    }

    private static func createOriginalSessionsAndReceipts(on transaction: any Database) async throws {
        try await transaction.schema("task_sessions")
            .id()
            .field("task_id", .string, .required, .references("task_occurrences", "id", onDelete: .restrict))
            .field("evidence", .string, .required)
            .unique(on: "task_id")
            .create()
        // One accepted outcome per occurrence: a completion, a failure or an excusal, never two.
        try await transaction.schema("task_completions")
            .id()
            .field("task_id", .string, .required, .references("task_occurrences", "id", onDelete: .restrict))
            .field("session_id", .uuid, .required, .references("task_sessions", "id", onDelete: .restrict))
            .field("command_id", .uuid, .required)
            .field("response_artifact_id", .uuid, .required, .references("stored_artifacts", "id", onDelete: .restrict))
            .field("version", .int64, .required, .sql(unsafeRaw: "CHECK (version > 0)"))
            .field("receipt", .string, .required)
            .unique(on: "task_id")
            .unique(on: "session_id")
            .unique(on: "response_artifact_id")
            .create()
        try await transaction.schema("task_failures")
            .id()
            .field("task_id", .string, .required, .references("task_occurrences", "id", onDelete: .restrict))
            .field("session_id", .uuid, .required, .references("task_sessions", "id", onDelete: .restrict))
            .field("command_id", .uuid, .required)
            .field("version", .int64, .required, .sql(unsafeRaw: "CHECK (version > 0)"))
            .field("receipt", .string, .required)
            .unique(on: "task_id")
            .unique(on: "session_id")
            .create()
        try await transaction.schema("task_excusals")
            .id()
            .field("task_id", .string, .required, .references("task_occurrences", "id", onDelete: .restrict))
            .field("version", .int64, .required, .sql(unsafeRaw: "CHECK (version > 0)"))
            .field("excused_at", .datetime, .required)
            .unique(on: "task_id")
            .create()
    }

    @Test
    func originalInstalledTaskSchemaRequiresAFreshDatabaseEvenWhenEmpty() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let guardMigration = ProtectTaskHistory()
            let derivations = CreateTaskObservationDerivations()
            // The original layout predates the derivation foreign keys to the task tables.
            try await derivations.revert(on: app.db)
            try await guardMigration.revert(on: app.db)
            try await CreateTaskCompletions().revert(on: app.db)
            try await app.db.schema("task_occurrences").delete()
            try await Self.createOriginalOccurrences(on: app.db)
            try await Self.createOriginalSessionsAndReceipts(on: app.db)
            // Keep the original create migrations recorded under their real names.
            try await sql.raw("""
                DELETE FROM _fluent_migrations WHERE name IN (\(bind: guardMigration.name), \(bind: derivations.name))
                """)
                .run()

            await #expect {
                try await app.autoMigrate()
            } throws: { ($0 as? ServerError)?.detail == "Task history requires a fresh database with the current task schema" }

            let logged = try await sql.raw("""
                SELECT name FROM _fluent_migrations WHERE name IN (\(bind: guardMigration.name), \(bind: derivations.name))
                """)
                .first()
            #expect(logged == nil)
            for table in ["task_occurrences", "task_sessions", "task_completions", "task_failures", "task_excusals"] {
                #expect(try await TaskCompletionFixture.count(table, on: app) == 0)
            }
        }
    }
}
