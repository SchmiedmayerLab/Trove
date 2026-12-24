//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentPostgresDriver
import SQLKit


/// Adds the published task plan, the enrollment closure base, the occurrences and their synchronization cursors.
///
/// The task plan has no PostgreSQL default: a database that already holds publications cannot be upgraded by
/// inventing their schedules. SQLite, which serves only fresh test databases, requires a default for the column.
struct CreateTaskOccurrences: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let postgres = transaction is any PostgresDatabase
            let plan = postgres ? "jsonb NOT NULL" : #"json NOT NULL DEFAULT '{"schedules":[]}'"#
            try await sql.raw("ALTER TABLE published_studies ADD COLUMN task_plan \(unsafeRaw: plan)").run()
            try await sql.raw("ALTER TABLE enrollments ADD COLUMN task_closure_base bigint").run()
            let timestamp: SQLQueryString = postgres ? "TIMESTAMPTZ" : "REAL"
            let version: SQLQueryString = postgres ? "BIGINT" : "INTEGER"
            // Use only the explicit primary key as the SQLite row identity.
            let tableOptions: SQLQueryString = postgres ? "" : "WITHOUT ROWID"
            // A runtime enrollment delete must not cascade past the task occurrence grants.
            let enrollmentDelete: SQLQueryString = postgres ? "RESTRICT" : "CASCADE"
            // Open-ended windows have no cutoff. Closure records the removal time without an individual version.
            try await sql.raw("""
                CREATE TABLE task_occurrences (
                    id TEXT PRIMARY KEY,
                    enrollment_id UUID NOT NULL REFERENCES enrollments(id) ON DELETE \(enrollmentDelete),
                    publication_id UUID NOT NULL REFERENCES published_studies(id) ON DELETE RESTRICT,
                    due_at \(timestamp) NOT NULL,
                    cutoff_at \(timestamp),
                    assigned_version \(version) NOT NULL CHECK (assigned_version > 0),
                    invalidated_version \(version) CHECK (invalidated_version > assigned_version),
                    assigned_at \(timestamp) NOT NULL,
                    invalidated_at \(timestamp) CHECK (invalidated_at IS NOT NULL OR invalidated_version IS NULL),
                    projection TEXT NOT NULL,
                    UNIQUE (enrollment_id, assigned_version),
                    UNIQUE (enrollment_id, invalidated_version)
                ) \(tableOptions)
                """)
                .run()
            try await Self.protectHistory(on: sql, postgres: postgres)
            try await Self.createCursors(on: transaction)
            try await sql.raw(
                "CREATE INDEX task_open_assignments ON task_occurrences(enrollment_id, assigned_version) WHERE invalidated_version IS NULL"
            )
                .run()
            try await sql.raw("CREATE INDEX task_assignment_window ON task_occurrences(enrollment_id, due_at, id)").run()
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            if transaction is any PostgresDatabase {
                try await sql.raw("LOCK TABLE public.task_occurrences IN ACCESS EXCLUSIVE MODE").run()
                // The transaction restores the invalidation guard when retained history refuses the revert.
                try await sql.raw("DROP TRIGGER task_invalidation_write_once ON public.task_occurrences").run()
                try await sql.raw("DROP TRIGGER task_invalidation_no_delete ON public.task_occurrences").run()
                try await sql.raw("DROP FUNCTION public.trove_reject_task_invalidation_change()").run()
            }
            guard try await sql.raw("SELECT id FROM task_occurrences LIMIT 1").all().isEmpty else {
                throw ServerError.conflict("Task history must be retained")
            }
            try await transaction.schema("task_sync_cursors").delete()
            try await transaction.schema("task_occurrences").delete()
            try await sql.raw("ALTER TABLE enrollments DROP COLUMN task_closure_base").run()
            try await sql.raw("ALTER TABLE published_studies DROP COLUMN task_plan").run()
        }
    }
}


extension CreateTaskOccurrences {
    private static func protectHistory(on sql: any SQLDatabase, postgres: Bool) async throws {
        if !postgres {
            try await protectSQLiteAssignments(on: sql)
        }
        try await protectInvalidation(on: sql, postgres: postgres)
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

    private static func protectSQLiteAssignments(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE TRIGGER task_assignment_no_delete BEFORE DELETE ON task_occurrences
            BEGIN SELECT RAISE(ABORT, 'Task assignment must be retained'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER task_assignment_no_update
            BEFORE UPDATE OF id, enrollment_id, publication_id, due_at, cutoff_at, assigned_version, assigned_at, projection
            ON task_occurrences
            BEGIN SELECT RAISE(ABORT, 'Task assignment is immutable'); END
            """)
            .run()
        // SQLite REPLACE can delete a conflicting row without firing its delete trigger.
        try await sql.raw("""
            CREATE TRIGGER task_assignment_no_replace BEFORE INSERT ON task_occurrences
            WHEN EXISTS (
                SELECT 1 FROM task_occurrences t WHERE t.id = NEW.id OR (t.enrollment_id = NEW.enrollment_id AND (
                    t.assigned_version = NEW.assigned_version OR t.invalidated_version = NEW.invalidated_version
                ))
            )
            BEGIN SELECT RAISE(ABORT, 'Task assignment must be retained'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER task_invalidation_no_update_replace BEFORE UPDATE OF invalidated_version ON task_occurrences
            WHEN EXISTS (
                SELECT 1 FROM task_occurrences t WHERE t.enrollment_id = NEW.enrollment_id
                AND t.id <> OLD.id AND t.invalidated_version = NEW.invalidated_version
            )
            BEGIN SELECT RAISE(ABORT, 'Task assignment must be retained'); END
            """)
            .run()
    }

    private static func createCursors(on transaction: any Database) async throws {
        guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        try await transaction.schema("task_sync_cursors")
            .id()
            .field("enrollment_id", .uuid, .required, .references("enrollments", "id", onDelete: .cascade))
            .field("participant_id", .uuid, .required)
            .field("projection_version", .int, .required)
            .field("enrollment_version", .int64, .required)
            .field("active", .bool, .required)
            .field("after_version", .int64, .required)
            .field("upper_version", .int64)
            .field("snapshot", .bool, .required)
            .field("expires_at", .datetime, .required)
            .create()
        try await sql.raw("CREATE INDEX task_cursor_expiry ON task_sync_cursors(enrollment_id, expires_at)").run()
    }
}
