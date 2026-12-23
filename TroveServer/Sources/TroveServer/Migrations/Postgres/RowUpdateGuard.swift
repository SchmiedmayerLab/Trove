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


/// A trigger that refuses every update of a table's rows that its condition does not admit.
/// Conditions and table names are compile-time constants, never request-provided SQL fragments.
/// Conditions compare with `=`, so they may name only columns that are NOT NULL.
enum RowUpdateGuard {
    static func create(table: String, admits condition: String, message: String, on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        if database is any PostgresDatabase {
            try await sql.raw("""
                CREATE FUNCTION \(unsafeRaw: functionName(table))() RETURNS trigger AS $$
                BEGIN
                    IF NOT (\(unsafeRaw: condition)) THEN
                        RAISE EXCEPTION '\(unsafeRaw: message)' USING ERRCODE = '23514';
                    END IF;
                    RETURN NEW;
                END;
                $$ LANGUAGE plpgsql
                """)
                .run()
            try await sql.raw("""
                CREATE TRIGGER \(unsafeRaw: table)_update_guard BEFORE UPDATE
                ON \(unsafeRaw: table) FOR EACH ROW EXECUTE FUNCTION \(unsafeRaw: functionName(table))()
                """)
                .run()
            try await sql.raw("REVOKE ALL ON FUNCTION \(unsafeRaw: functionName(table))() FROM PUBLIC").run()
        } else {
            try await sql.raw("""
                CREATE TRIGGER \(unsafeRaw: table)_update_guard BEFORE UPDATE ON \(unsafeRaw: table)
                WHEN NOT (\(unsafeRaw: condition))
                BEGIN SELECT RAISE(ABORT, '\(unsafeRaw: message)'); END
                """)
                .run()
        }
    }

    /// Call after dropping the table, which drops its trigger.
    static func drop(table: String, on database: any Database) async throws {
        guard database is any PostgresDatabase, let sql = database as? any SQLDatabase else {
            return
        }
        try await sql.raw("DROP FUNCTION \(unsafeRaw: functionName(table))()").run()
    }

    private static func functionName(_ table: String) -> String {
        "trove_guard_\(table)_update"
    }
}
