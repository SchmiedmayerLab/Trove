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


/// Source and installation identities retain history and permit only irreversible revocation.
enum RevocableSourceSchema {
    static func protect(table: String, immutableColumns: [String], on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let postgres = database is any PostgresDatabase
        let differs = postgres ? "IS DISTINCT FROM" : "IS NOT"
        // Names are fixed migration declarations, never values from a request.
        let changed = immutableColumns.map { "NEW.\($0) \(differs) OLD.\($0)" }.joined(separator: " OR ")
        let condition = "(\(changed)) OR (OLD.revoked_at IS NOT NULL AND NEW.revoked_at \(differs) OLD.revoked_at)"
        if postgres {
            try await protectPostgres(table: table, condition: condition, on: sql)
        } else {
            try await sql.raw("""
                CREATE TRIGGER \(ident: table + "_identity") BEFORE UPDATE ON \(ident: table)
                WHEN \(unsafeRaw: condition)
                BEGIN SELECT RAISE(ABORT, 'Source identity and revocation are immutable'); END
                """)
                .run()
            try await sql.raw("""
                CREATE TRIGGER \(ident: table + "_no_removal") BEFORE DELETE ON \(ident: table)
                BEGIN SELECT RAISE(ABORT, 'Source identity history is retained'); END
                """)
                .run()
        }
        try await protectInsertion(table: table, on: database, sql: sql)
    }

    private static func protectPostgres(table: String, condition: String, on sql: any SQLDatabase) async throws {
        let function = "trove_protect_" + table
        try await sql.raw("""
            CREATE FUNCTION \(ident: function)() RETURNS trigger AS $$
            BEGIN
                IF TG_OP <> 'UPDATE' THEN
                    RAISE EXCEPTION 'Source identity history is retained' USING ERRCODE = '23514';
                END IF;
                IF \(unsafeRaw: condition) THEN
                    RAISE EXCEPTION 'Source identity and revocation are immutable' USING ERRCODE = '23514';
                END IF;
                RETURN NEW;
            END;
            $$ LANGUAGE plpgsql
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER \(ident: table + "_identity") BEFORE UPDATE ON \(ident: table)
            FOR EACH ROW EXECUTE FUNCTION \(ident: function)()
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER \(ident: table + "_no_removal") BEFORE DELETE OR TRUNCATE ON \(ident: table)
            FOR EACH STATEMENT EXECUTE FUNCTION \(ident: function)()
            """)
            .run()
        try await sql.raw("REVOKE ALL ON FUNCTION \(ident: function)() FROM PUBLIC").run()
        try await sql.raw("ALTER TABLE \(ident: table) ENABLE ALWAYS TRIGGER \(ident: table + "_identity")").run()
        try await sql.raw("ALTER TABLE \(ident: table) ENABLE ALWAYS TRIGGER \(ident: table + "_no_removal")").run()
    }

    private static func insertionCondition(table: String, namespace: SQLQueryString) -> (SQLQueryString, SQLQueryString) {
        let invalid: SQLQueryString
        let duplicate: SQLQueryString
        if table == "source_bindings" {
            invalid = """
                EXISTS (SELECT 1 FROM \(namespace)audit_events a WHERE a.action = 'source.revoked' AND (
                    lower(CAST(a.source_binding_id AS TEXT)) = lower(CAST(NEW.id AS TEXT))
                    OR lower(CAST(a.target_id AS TEXT)) = lower(CAST(NEW.id AS TEXT))
                    OR a.target_version LIKE 'source-retirement.v1:%:%:' || lower(CAST(NEW.key_id AS TEXT)) || ':%'
                    OR (NEW.kind = 'participant-app' AND a.participant_id = NEW.participant_id
                        AND a.target_version LIKE 'source-retirement.v1:%:' || NEW.repository_kind || ':%')))
                """
            duplicate = """
                EXISTS (SELECT 1 FROM source_bindings WHERE id = NEW.id OR key_id = NEW.key_id
                    OR (NEW.kind = 'participant-app' AND kind = 'participant-app'
                        AND participant_id = NEW.participant_id AND repository_kind = NEW.repository_kind))
                """
        } else {
            invalid = """
                EXISTS (SELECT 1 FROM \(namespace)audit_events a WHERE
                    (a.action = 'source.installation.revoked' AND lower(CAST(a.participant_id AS TEXT)) = lower(CAST(NEW.participant_id AS TEXT))
                        AND lower(CAST(a.target_id AS TEXT)) = lower(CAST(NEW.registration_id AS TEXT)))
                    OR (a.action = 'source.revoked' AND lower(CAST(a.source_binding_id AS TEXT)) = lower(CAST(NEW.source_id AS TEXT))))
                OR EXISTS (SELECT 1 FROM \(namespace)source_bindings s WHERE s.id = NEW.source_id AND s.revoked_at IS NOT NULL)
                """
            duplicate = """
                EXISTS (SELECT 1 FROM source_installations WHERE lower(CAST(participant_id AS TEXT)) = lower(CAST(NEW.participant_id AS TEXT))
                    AND lower(CAST(registration_id AS TEXT)) = lower(CAST(NEW.registration_id AS TEXT)))
                """
        }
        return (invalid, duplicate)
    }

    private static func protectInsertion(table: String, on database: any Database, sql: any SQLDatabase) async throws {
        let postgres = database is any PostgresDatabase
        let namespace: SQLQueryString = postgres ? "public." : ""
        let (invalid, duplicate) = insertionCondition(table: table, namespace: namespace)
        let name = table + "_retirement_insert"
        if postgres {
            try await sql.raw("""
                CREATE FUNCTION public.\(ident: name)() RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog AS $$
                BEGIN
                    IF \(invalid) THEN RAISE EXCEPTION 'Retired source identity' USING ERRCODE = '23514'; END IF;
                    RETURN NEW;
                END;
                $$
                """)
                .run()
            try await sql.raw("REVOKE ALL ON FUNCTION public.\(ident: name)() FROM PUBLIC").run()
            try await sql.raw("""
                CREATE TRIGGER \(ident: name) BEFORE INSERT ON public.\(ident: table)
                FOR EACH ROW EXECUTE FUNCTION public.\(ident: name)()
                """)
                .run()
            try await sql.raw("ALTER TABLE public.\(ident: table) ENABLE ALWAYS TRIGGER \(ident: name)").run()
        } else {
            try await sql.raw("""
                CREATE TRIGGER \(ident: name) BEFORE INSERT ON \(ident: table) WHEN (\(invalid)) OR (\(duplicate))
                BEGIN SELECT RAISE(ABORT, 'Retired source identity'); END
                """)
                .run()
        }
    }
}
