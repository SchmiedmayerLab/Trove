//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentPostgresDriver
import SQLKit


struct CreateInferencePlatformDefault: AsyncMigration {
    private static let matchingAudit: SQLQueryString = """
        EXISTS (
            SELECT 1 FROM audit_events AS audit
            JOIN inference_route_registrations AS route ON route.route_id = NEW.route_id
            WHERE audit.id = NEW.audit_id AND audit.scope_kind = 'platform'
                AND audit.action = 'inference.platform.default.changed' AND audit.outcome = 'succeeded'
                AND audit.target_id = NEW.revision
                AND CAST(NEW.revision AS TEXT) <> '00000000-0000-0000-0000-000000000000'
                AND audit.target_version = lower(CAST(OLD.revision AS TEXT)) || ':' || route.route_id
                    || ':' || CAST(route.generation AS TEXT) || ':' || route.evidence_sha256
                AND route.generation = NEW.route_generation AND NOT route.retired
        )
        """

    private static func preparePostgresGuards(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION public.trove_guard_inference_platform_default() RETURNS trigger
            SET search_path = pg_catalog, public, pg_temp AS $$
            BEGIN
                IF pg_catalog.current_setting('transaction_isolation') <> 'read committed' THEN
                    RAISE EXCEPTION 'Platform default changes require read committed isolation' USING ERRCODE = '23514';
                END IF;
                -- A direct writer already holds the singleton row. Do not wait for the route lock in reverse order.
                IF NEW.route_id IS NULL OR NOT pg_catalog.pg_try_advisory_xact_lock_shared(
                    pg_catalog.hashtext('trove-inference-route-registration'), pg_catalog.hashtext(NEW.route_id COLLATE "C")
                ) THEN
                    RAISE EXCEPTION 'Platform default route registration is changing' USING ERRCODE = '40001';
                END IF;
                IF NEW.singleton IS DISTINCT FROM OLD.singleton OR NEW.revision IS NOT DISTINCT FROM OLD.revision
                    OR NEW.audit_id IS NOT DISTINCT FROM OLD.audit_id OR NOT \(matchingAudit) THEN
                    RAISE EXCEPTION 'Platform default change requires exact route and audit evidence' USING ERRCODE = '23514';
                END IF;
                RETURN NEW;
            END;
            $$ LANGUAGE plpgsql
            """)
            .run()
        try await sql.raw("REVOKE ALL ON FUNCTION public.trove_guard_inference_platform_default() FROM PUBLIC").run()
        try await sql.raw("""
            CREATE TRIGGER inference_platform_default_update BEFORE UPDATE ON public.inference_platform_default
            FOR EACH ROW EXECUTE FUNCTION public.trove_guard_inference_platform_default()
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER inference_platform_default_preserve BEFORE DELETE OR TRUNCATE ON public.inference_platform_default
            FOR EACH STATEMENT EXECUTE FUNCTION public.trove_preserve_inference_history()
            """)
            .run()
    }

    private static func prepareSQLiteGuards(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE TRIGGER inference_platform_default_update BEFORE UPDATE ON inference_platform_default
            WHEN NEW.singleton IS NOT OLD.singleton OR NEW.revision IS OLD.revision
                OR NEW.audit_id IS OLD.audit_id OR NOT \(matchingAudit)
            BEGIN SELECT RAISE(ABORT, 'Platform default change requires exact route and audit evidence'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER inference_platform_default_preserve BEFORE DELETE ON inference_platform_default
            BEGIN SELECT RAISE(ABORT, 'Platform default history is retained'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER inference_platform_default_no_replacement BEFORE INSERT ON inference_platform_default
            BEGIN SELECT RAISE(ABORT, 'Platform default history is retained'); END
            """)
            .run()
    }

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let generationCheck: SQLQueryString = transaction is any PostgresDatabase
                ? "route_generation > 0"
                : "typeof(route_generation) = 'integer' AND route_generation > 0"
            try await sql.raw("""
                CREATE TABLE inference_platform_default (
                    singleton INTEGER PRIMARY KEY NOT NULL CHECK (singleton = 1),
                    revision UUID NOT NULL UNIQUE,
                    route_id TEXT REFERENCES inference_route_registrations(route_id) ON DELETE RESTRICT,
                    route_generation BIGINT,
                    audit_id UUID UNIQUE REFERENCES audit_events(id) ON DELETE RESTRICT,
                    CHECK (
                        (route_id IS NULL AND route_generation IS NULL AND audit_id IS NULL)
                        OR (route_id IS NOT NULL AND route_generation IS NOT NULL AND audit_id IS NOT NULL AND \(generationCheck))
                    )
                )
                """)
                .run()
            try await sql.raw("""
                INSERT INTO inference_platform_default (singleton, revision) VALUES (1, '00000000-0000-0000-0000-000000000000')
                """)
                .run()
            if transaction is any PostgresDatabase {
                try await Self.preparePostgresGuards(on: sql)
            } else {
                try await Self.prepareSQLiteGuards(on: sql)
            }
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            if transaction is any PostgresDatabase {
                try await sql.raw("LOCK TABLE inference_platform_default IN ACCESS EXCLUSIVE MODE").run()
            }
            guard try await sql.raw("SELECT audit_id FROM inference_platform_default WHERE audit_id IS NOT NULL").all().isEmpty else {
                throw CreateInferenceConnections.RollbackError.retainedHistory
            }
            try await transaction.schema("inference_platform_default").delete()
            if transaction is any PostgresDatabase {
                try await sql.raw("DROP FUNCTION public.trove_guard_inference_platform_default()").run()
            }
        }
    }
}
