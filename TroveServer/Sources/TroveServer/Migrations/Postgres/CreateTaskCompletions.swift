// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import SQLKit


struct CreateTaskCompletions: AsyncMigration {
    private static let outcomes = ["task_completions", "task_failures", "task_excusals"]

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
                CONSTRAINT task_completion_task_key UNIQUE (id, task_id),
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
            if postgres {
                try await Self.protectPostgresOutcomes(on: sql)
            } else {
                try await Self.protectSQLiteOutcomes(on: sql)
            }
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw ServerError.unexpectedError }
            if transaction is any PostgresDatabase {
                try await sql.raw("""
                    LOCK TABLE public.task_completions, public.task_failures, public.task_excusals, public.task_sessions,
                        public.task_outcome_claims IN ACCESS EXCLUSIVE MODE
                    """)
                    .run()
                guard try await sql.raw("SELECT 1 FROM public.task_outcome_claims LIMIT 1").all().isEmpty else {
                    throw ServerError.conflict("Task outcome claims must be retained")
                }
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
                try await sql.raw("DROP TABLE public.task_outcome_claims").run()
                try await sql.raw("DROP FUNCTION public.trove_claim_task_outcome()").run()
                try await sql.raw("DROP FUNCTION public.trove_reject_task_session_mutation()").run()
            }
        }
    }
}


extension CreateTaskCompletions {
    private static func protectPostgresOutcomes(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE TABLE public.task_outcome_claims (
                task_id text PRIMARY KEY REFERENCES public.task_occurrences(id) ON DELETE RESTRICT
            )
            """)
            .run()
        try await sql.raw("REVOKE ALL ON public.task_outcome_claims FROM PUBLIC").run()
        // A unique index arbitrates across transactions even when their snapshots cannot see each other's outcomes.
        // The restricted runtime can write a claim only through an accepted receipt insert.
        try await sql.raw("""
            CREATE FUNCTION public.trove_claim_task_outcome() RETURNS trigger
            LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
            BEGIN
                IF TG_OP <> 'INSERT' THEN
                    RAISE EXCEPTION 'Task outcome history is append-only' USING ERRCODE = '23514';
                END IF;
                INSERT INTO public.task_outcome_claims (task_id) VALUES (NEW.task_id);
                RETURN NEW;
            END;
            $$
            """)
            .run()
        try await sql.raw("REVOKE ALL ON FUNCTION public.trove_claim_task_outcome() FROM PUBLIC").run()
        for table in outcomes {
            try await sql.raw("""
                CREATE TRIGGER task_outcome_claim AFTER INSERT ON public.\(ident: table)
                FOR EACH ROW EXECUTE FUNCTION public.trove_claim_task_outcome()
                """)
                .run()
            try await sql.raw("""
                CREATE TRIGGER task_outcome_no_mutation BEFORE UPDATE OR DELETE OR TRUNCATE ON public.\(ident: table)
                FOR EACH STATEMENT EXECUTE FUNCTION public.trove_claim_task_outcome()
                """)
                .run()
        }
    }

    private static func protectSQLiteOutcomes(on sql: any SQLDatabase) async throws {
        for table in outcomes {
            // SQLite serializes writers. ABORT keeps the check effective with any outer conflict policy.
            let otherTables = outcomes.filter { $0 != table }
            let conflicts: SQLQueryString = """
                EXISTS (SELECT 1 FROM \(ident: otherTables[0]) WHERE task_id = NEW.task_id)
                OR EXISTS (SELECT 1 FROM \(ident: otherTables[1]) WHERE task_id = NEW.task_id)
                """
            try await sql.raw("""
                CREATE TRIGGER \(ident: table + "_claim") BEFORE INSERT ON \(ident: table) WHEN \(conflicts)
                BEGIN SELECT RAISE(ABORT, 'Task already has a terminal outcome'); END
                """)
                .run()
            try await protectSQLiteOutcomeHistory(table, on: sql)
        }
    }

    private static func protectSQLiteOutcomeHistory(_ table: String, on sql: any SQLDatabase) async throws {
        for operation in ["UPDATE", "DELETE"] {
            try await sql.raw("""
                CREATE TRIGGER \(ident: table + "_no_" + operation.lowercased())
                BEFORE \(unsafeRaw: operation) ON \(ident: table)
                BEGIN SELECT RAISE(ABORT, 'Task outcome history is append-only'); END
                """)
                .run()
        }
        // Reject same-table uniqueness conflicts before SQLite can replace the existing receipt.
        let session: SQLQueryString = table == "task_excusals" ? "" : "OR session_id = NEW.session_id"
        let artifact: SQLQueryString = table == "task_completions" ? "OR response_artifact_id = NEW.response_artifact_id" : ""
        try await sql.raw("""
            CREATE TRIGGER \(ident: table + "_no_replace") BEFORE INSERT ON \(ident: table)
            WHEN EXISTS (
                SELECT 1 FROM \(ident: table) WHERE id = NEW.id OR task_id = NEW.task_id \(session) \(artifact)
            )
            BEGIN SELECT RAISE(ABORT, 'Task outcome history is append-only'); END
            """)
            .run()
    }
}
