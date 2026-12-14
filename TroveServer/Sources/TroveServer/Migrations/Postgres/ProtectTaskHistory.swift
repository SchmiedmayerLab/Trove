// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import SQLKit


/// Enforces task history invariants once all three receipt tables exist.
struct ProtectTaskHistory: AsyncMigration {
    private static let outcomes = ["task_completions", "task_failures", "task_excusals"]

    private static let incompatibleLayout = "Task history requires a fresh database with the current task schema"

    private static func requirePostgresLayout(on sql: any SQLDatabase) async throws {
        let missing = try await sql.raw("""
            WITH required (source, target, source_columns, target_columns) AS (
                VALUES
                    ('public.task_completions'::regclass, 'public.task_sessions'::regclass,
                        ARRAY['task_id', 'session_id']::name[], ARRAY['task_id', 'id']::name[]),
                    ('public.task_failures'::regclass, 'public.task_sessions'::regclass,
                        ARRAY['task_id', 'session_id']::name[], ARRAY['task_id', 'id']::name[]),
                    ('public.task_occurrences'::regclass, 'public.enrollments'::regclass,
                        ARRAY['enrollment_id']::name[], ARRAY['id']::name[])
            )
            SELECT 1 FROM required r WHERE NOT EXISTS (
                SELECT 1 FROM pg_catalog.pg_constraint c
                WHERE c.conrelid = r.source AND c.confrelid = r.target AND c.contype = 'f'
                    AND c.confdeltype = 'r' AND c.convalidated
                    AND ARRAY(
                        SELECT a.attname FROM pg_catalog.pg_attribute a
                        WHERE a.attrelid = c.conrelid AND a.attnum = ANY(c.conkey)
                        ORDER BY array_position(c.conkey, a.attnum)
                    ) = r.source_columns
                    AND ARRAY(
                        SELECT a.attname FROM pg_catalog.pg_attribute a
                        WHERE a.attrelid = c.confrelid AND a.attnum = ANY(c.confkey)
                        ORDER BY array_position(c.confkey, a.attnum)
                    ) = r.target_columns
            )
            """)
            .first()
        let sessionGuard = try await sql.raw("""
            SELECT 1 FROM pg_catalog.pg_trigger
            WHERE tgrelid = 'public.task_sessions'::regclass AND tgname = 'task_session_no_mutation'
                AND NOT tgisinternal AND tgenabled IN ('O', 'A')
                AND tgfoid = to_regprocedure('public.trove_reject_task_session_mutation()')
            """)
            .first()
        guard missing == nil, sessionGuard != nil else { throw ServerError.conflict(incompatibleLayout) }
    }

    private static func requireSQLiteLayout(on sql: any SQLDatabase) async throws {
        let guards = try await sql.raw("""
            SELECT name FROM main.sqlite_schema WHERE type = 'trigger' AND (
                (tbl_name = 'task_sessions' AND name IN (
                    'task_session_no_update', 'task_session_no_delete', 'task_session_no_replace'
                ))
                OR (tbl_name = 'task_occurrences' AND name IN (
                    'task_assignment_no_delete', 'task_assignment_no_update', 'task_assignment_no_replace',
                    'task_invalidation_no_update_replace'
                ))
            )
            """)
            .all()
        guard guards.count == 7 else { throw ServerError.conflict(incompatibleLayout) }
        for table in ["task_completions", "task_failures"] {
            let pair = try await sql.raw("""
                SELECT a.id FROM pragma_foreign_key_list(\(bind: table), 'main') a
                JOIN pragma_foreign_key_list(\(bind: table), 'main') b ON b.id = a.id
                WHERE a."table" = 'task_sessions' AND a.on_delete = 'RESTRICT'
                    AND a.seq = 0 AND a."from" = 'task_id' AND a."to" = 'task_id'
                    AND b.seq = 1 AND b."from" = 'session_id' AND b."to" = 'id'
                """)
                .first()
            guard pair != nil else { throw ServerError.conflict(incompatibleLayout) }
        }
    }

    private static func protectInvalidation(on sql: any SQLDatabase, postgres: Bool) async throws {
        let changed: SQLQueryString = """
            OLD.invalidated_at IS NOT NULL AND (
                NEW.invalidated_at IS DISTINCT FROM OLD.invalidated_at
                OR NEW.invalidated_version IS DISTINCT FROM OLD.invalidated_version
            )
            """
        if postgres {
            try await sql.raw("""
                CREATE FUNCTION public.trove_reject_task_invalidation_change() RETURNS trigger
                LANGUAGE plpgsql SET search_path = pg_catalog AS $$
                BEGIN
                    RAISE EXCEPTION 'Task invalidation is write-once' USING ERRCODE = '23514';
                END;
                $$
                """)
                .run()
            try await sql.raw("""
                CREATE TRIGGER task_invalidation_write_once BEFORE UPDATE ON public.task_occurrences
                FOR EACH ROW WHEN (\(changed)) EXECUTE FUNCTION public.trove_reject_task_invalidation_change()
                """)
                .run()
            try await sql.raw("""
                CREATE TRIGGER task_invalidation_no_delete BEFORE DELETE ON public.task_occurrences
                FOR EACH ROW WHEN (OLD.invalidated_at IS NOT NULL) EXECUTE FUNCTION public.trove_reject_task_invalidation_change()
                """)
                .run()
        } else {
            try await sql.raw("""
                CREATE TRIGGER task_invalidation_write_once BEFORE UPDATE ON task_occurrences WHEN \(changed)
                BEGIN SELECT RAISE(ABORT, 'Task invalidation is write-once'); END
                """)
                .run()
        }
    }

    private static func requireEmptyOutcomes(on sql: any SQLDatabase, conflict: String) async throws {
        for table in outcomes {
            guard try await sql.raw("SELECT 1 FROM \(ident: table) LIMIT 1").all().isEmpty else {
                throw ServerError.conflict(conflict)
            }
        }
    }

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

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let postgres = transaction is any PostgresDatabase
            if postgres {
                // Keep the prerequisite layout stable and receipts empty until the guards are installed.
                try await sql.raw("""
                    LOCK TABLE public.task_occurrences, public.task_sessions,
                        public.task_completions, public.task_failures, public.task_excusals IN SHARE ROW EXCLUSIVE MODE
                    """)
                    .run()
                try await Self.requirePostgresLayout(on: sql)
            } else {
                try await Self.requireSQLiteLayout(on: sql)
            }
            try await Self.requireEmptyOutcomes(on: sql, conflict: "Task outcome guards require empty receipt tables")
            try await Self.protectInvalidation(on: sql, postgres: postgres)
            if postgres {
                try await Self.protectPostgresOutcomes(on: sql)
            } else {
                try await Self.protectSQLiteOutcomes(on: sql)
            }
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let postgres = transaction is any PostgresDatabase
            if postgres {
                // Hold the receipt and occurrence locks through the checks and trigger removal.
                try await sql.raw("""
                    LOCK TABLE public.task_completions, public.task_failures, public.task_excusals,
                        public.task_outcome_claims, public.task_occurrences IN ACCESS EXCLUSIVE MODE
                    """)
                    .run()
                guard try await sql.raw("SELECT 1 FROM public.task_outcome_claims LIMIT 1").all().isEmpty else {
                    throw ServerError.conflict("Task outcome claims must be retained")
                }
            }
            try await Self.requireEmptyOutcomes(on: sql, conflict: "Task outcome history must be retained")
            guard try await sql.raw("SELECT 1 FROM task_occurrences WHERE invalidated_at IS NOT NULL LIMIT 1").all().isEmpty else {
                throw ServerError.conflict("Task invalidation must be retained")
            }
            if postgres {
                for table in Self.outcomes {
                    try await sql.raw("DROP TRIGGER task_outcome_claim ON public.\(ident: table)").run()
                    try await sql.raw("DROP TRIGGER task_outcome_no_mutation ON public.\(ident: table)").run()
                }
                try await sql.raw("DROP TRIGGER task_invalidation_write_once ON public.task_occurrences").run()
                try await sql.raw("DROP TRIGGER task_invalidation_no_delete ON public.task_occurrences").run()
                try await sql.raw("DROP FUNCTION public.trove_claim_task_outcome()").run()
                try await sql.raw("DROP FUNCTION public.trove_reject_task_invalidation_change()").run()
                try await sql.raw("DROP TABLE public.task_outcome_claims").run()
            } else {
                for table in Self.outcomes {
                    for suffix in ["_claim", "_no_update", "_no_delete", "_no_replace"] {
                        try await sql.raw("DROP TRIGGER \(ident: table + suffix)").run()
                    }
                }
                try await sql.raw("DROP TRIGGER task_invalidation_write_once").run()
            }
        }
    }
}
