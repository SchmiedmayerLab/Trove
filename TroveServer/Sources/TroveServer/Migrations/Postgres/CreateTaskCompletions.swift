// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import SQLKit


struct CreateTaskCompletions: AsyncMigration {
    private static func createReceipts(on sql: any SQLDatabase, postgres: Bool) async throws {
        let timestamp: SQLQueryString = postgres ? "TIMESTAMPTZ" : "REAL"
        let version: SQLQueryString = postgres ? "BIGINT" : "INTEGER"
        // Receipt uniqueness covers every SQLite row identity, including for INSERT OR REPLACE.
        let tableOptions: SQLQueryString = postgres ? "" : "WITHOUT ROWID"
        try await sql.raw("""
            CREATE TABLE task_completions (
                id UUID PRIMARY KEY,
                task_id TEXT NOT NULL UNIQUE,
                session_id UUID NOT NULL UNIQUE,
                command_id UUID NOT NULL,
                response_artifact_id UUID NOT NULL UNIQUE REFERENCES stored_artifacts(id) ON DELETE RESTRICT,
                version \(version) NOT NULL CHECK (version > 0),
                receipt TEXT NOT NULL,
                FOREIGN KEY (task_id, session_id) REFERENCES task_sessions(task_id, id) ON DELETE RESTRICT
            ) \(tableOptions)
            """)
            .run()
        try await sql.raw("""
            CREATE TABLE task_failures (
                id UUID PRIMARY KEY,
                task_id TEXT NOT NULL UNIQUE,
                session_id UUID NOT NULL UNIQUE,
                command_id UUID NOT NULL,
                version \(version) NOT NULL CHECK (version > 0),
                receipt TEXT NOT NULL,
                FOREIGN KEY (task_id, session_id) REFERENCES task_sessions(task_id, id) ON DELETE RESTRICT
            ) \(tableOptions)
            """)
            .run()
        try await sql.raw("""
            CREATE TABLE task_excusals (
                id UUID PRIMARY KEY,
                task_id TEXT NOT NULL UNIQUE REFERENCES task_occurrences(id) ON DELETE RESTRICT,
                version \(version) NOT NULL CHECK (version > 0),
                excused_at \(timestamp) NOT NULL
            ) \(tableOptions)
            """)
            .run()
    }

    private static func createSessions(on database: any Database, sql: any SQLDatabase, postgres: Bool) async throws {
        if postgres {
            try await database.schema("task_sessions")
                .id()
                .field("task_id", .string, .required, .references("task_occurrences", "id", onDelete: .restrict))
                .field("evidence", .string, .required)
                .unique(on: "task_id")
                .unique(on: "task_id", "id")
                .create()
            try await sql.raw("""
                CREATE FUNCTION public.trove_reject_task_session_mutation() RETURNS trigger
                LANGUAGE plpgsql SET search_path = pg_catalog AS $$
                BEGIN
                    RAISE EXCEPTION 'Task confirmation is immutable' USING ERRCODE = '23514';
                END;
                $$
                """)
                .run()
            try await sql.raw("""
                CREATE TRIGGER task_session_no_mutation BEFORE UPDATE OR DELETE OR TRUNCATE ON public.task_sessions
                FOR EACH STATEMENT EXECUTE FUNCTION public.trove_reject_task_session_mutation()
                """)
                .run()
        } else {
            try await sql.raw("""
                CREATE TABLE task_sessions (
                    id UUID PRIMARY KEY,
                    task_id TEXT NOT NULL UNIQUE REFERENCES task_occurrences(id) ON DELETE RESTRICT,
                    evidence TEXT NOT NULL,
                    UNIQUE (task_id, id)
                ) WITHOUT ROWID
                """)
                .run()
            for operation in ["UPDATE", "DELETE"] {
                try await sql.raw("""
                    CREATE TRIGGER \(ident: "task_session_no_" + operation.lowercased())
                    BEFORE \(unsafeRaw: operation) ON task_sessions
                    BEGIN SELECT RAISE(ABORT, 'Task confirmation is immutable'); END
                    """)
                    .run()
            }
            // REPLACE can skip delete triggers. Ignore both uniqueness conflicts before replacement.
            // Confirmation uses DO NOTHING RETURNING and reports a conflict when no row is returned.
            try await sql.raw("""
                CREATE TRIGGER task_session_no_replace BEFORE INSERT ON task_sessions
                WHEN EXISTS (SELECT 1 FROM task_sessions WHERE id = NEW.id OR task_id = NEW.task_id)
                BEGIN SELECT RAISE(IGNORE); END
                """)
                .run()
        }
    }

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let postgres = transaction is any PostgresDatabase
            try await Self.createSessions(on: transaction, sql: sql, postgres: postgres)
            try await Self.createReceipts(on: sql, postgres: postgres)
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw ServerError.unexpectedError }
            if transaction is any PostgresDatabase {
                try await sql.raw("""
                    LOCK TABLE public.task_completions, public.task_failures, public.task_excusals, public.task_sessions
                    IN ACCESS EXCLUSIVE MODE
                    """)
                    .run()
            }
            for table in ["task_sessions", "task_completions", "task_failures", "task_excusals"] {
                guard try await sql.raw("SELECT id FROM \(ident: table) LIMIT 1").all().isEmpty else {
                    throw ServerError.conflict("Task outcome history must be retained")
                }
            }
            try await transaction.schema("task_excusals").delete()
            try await transaction.schema("task_failures").delete()
            try await transaction.schema("task_completions").delete()
            try await transaction.schema("task_sessions").delete()
            if transaction is any PostgresDatabase {
                try await sql.raw("DROP FUNCTION public.trove_reject_task_session_mutation()").run()
            }
        }
    }
}
