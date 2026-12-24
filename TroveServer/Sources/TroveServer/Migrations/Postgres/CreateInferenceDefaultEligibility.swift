//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentPostgresDriver
import SQLKit


struct CreateInferenceDefaultEligibility: AsyncMigration {
    private static let validTransition: SQLQueryString = """
        EXISTS (
            SELECT 1 FROM inference_platform_default AS settings
            JOIN inference_route_registrations AS route ON route.route_id = settings.route_id
            JOIN audit_events AS audit ON audit.id = NEW.audit_id
            WHERE settings.singleton = 1 AND settings.revision = NEW.default_revision
                AND route.generation = settings.route_generation AND NOT route.retired
                AND audit.scope_kind = 'platform' AND audit.action = 'inference.platform.default.eligibility.changed'
                AND audit.outcome = 'succeeded' AND audit.target_id = NEW.group_id
                AND audit.target_version = lower(CAST(NEW.default_revision AS TEXT)) || ':' ||
                    CAST(NEW.sequence AS TEXT) || ':' || CASE WHEN NEW.eligible THEN 'granted' ELSE 'revoked' END
        )
        AND NEW.sequence = 1 + COALESCE((
            SELECT max(previous.sequence) FROM inference_platform_default_eligibility AS previous
            WHERE previous.default_revision = NEW.default_revision AND previous.group_id = NEW.group_id
        ), 0)
        AND NEW.eligible <> COALESCE((
            SELECT previous.eligible FROM inference_platform_default_eligibility AS previous
            WHERE previous.default_revision = NEW.default_revision AND previous.group_id = NEW.group_id
            ORDER BY previous.sequence DESC LIMIT 1
        ), FALSE)
        """

    private static func preparePostgres(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION public.trove_guard_inference_default_eligibility() RETURNS trigger
            SET search_path = pg_catalog, public, pg_temp AS $$
            DECLARE selected_route TEXT;
            BEGIN
                IF pg_catalog.current_setting('transaction_isolation') <> 'read committed' THEN
                    RAISE EXCEPTION 'Default eligibility requires read committed isolation' USING ERRCODE = '23514';
                END IF;
                -- Match the application writer's lock order: team, route registration, then settings.
                PERFORM id FROM groups WHERE id = NEW.group_id FOR KEY SHARE;
                SELECT route_id INTO selected_route FROM inference_platform_default
                WHERE singleton = 1 AND revision = NEW.default_revision;
                IF selected_route IS NULL THEN
                    RAISE EXCEPTION 'Default registration or revision changed' USING ERRCODE = '40001';
                END IF;
                PERFORM pg_catalog.pg_advisory_xact_lock_shared(
                    pg_catalog.hashtext('trove-inference-route-registration'), pg_catalog.hashtext(selected_route COLLATE "C")
                );
                -- Conflict with protected readers and recheck the selection after waiting.
                PERFORM 1 FROM inference_platform_default
                WHERE singleton = 1 AND revision = NEW.default_revision AND route_id COLLATE "C" = selected_route
                FOR UPDATE;
                IF NOT FOUND THEN
                    RAISE EXCEPTION 'Default registration or revision changed' USING ERRCODE = '40001';
                END IF;
                IF NOT (\(validTransition)) THEN
                    RAISE EXCEPTION 'Default eligibility requires exact audit evidence and the next state' USING ERRCODE = '23514';
                END IF;
                RETURN NEW;
            END;
            $$ LANGUAGE plpgsql
            """)
            .run()
        try await sql.raw("REVOKE ALL ON FUNCTION public.trove_guard_inference_default_eligibility() FROM PUBLIC").run()
        try await sql.raw("""
            CREATE TRIGGER inference_default_eligibility_insert BEFORE INSERT ON public.inference_platform_default_eligibility
            FOR EACH ROW EXECUTE FUNCTION public.trove_guard_inference_default_eligibility()
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER inference_default_eligibility_preserve
            BEFORE UPDATE OR DELETE OR TRUNCATE ON public.inference_platform_default_eligibility
            FOR EACH STATEMENT EXECUTE FUNCTION public.trove_preserve_inference_history()
            """)
            .run()
    }

    private static func prepareSQLite(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE TRIGGER inference_default_eligibility_insert BEFORE INSERT ON inference_platform_default_eligibility
            WHEN NOT (\(validTransition)) OR EXISTS (
                SELECT 1 FROM inference_platform_default_eligibility WHERE audit_id = NEW.audit_id
            )
            BEGIN SELECT RAISE(ABORT, 'Default eligibility requires exact audit evidence and the next state'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER inference_default_eligibility_no_update BEFORE UPDATE ON inference_platform_default_eligibility
            BEGIN SELECT RAISE(ABORT, 'Default eligibility history is retained'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER inference_default_eligibility_no_delete BEFORE DELETE ON inference_platform_default_eligibility
            BEGIN SELECT RAISE(ABORT, 'Default eligibility history is retained'); END
            """)
            .run()
    }

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let postgres = transaction is any PostgresDatabase
            let valueCheck: SQLQueryString = postgres
                ? "sequence > 0"
                : "sequence > 0 AND typeof(sequence) = 'integer' AND typeof(eligible) = 'integer' AND eligible IN (0, 1)"
            try await sql.raw("""
                CREATE TABLE inference_platform_default_eligibility (
                    default_revision UUID NOT NULL,
                    group_id UUID NOT NULL REFERENCES groups(id) ON DELETE RESTRICT,
                    sequence BIGINT NOT NULL,
                    eligible BOOLEAN NOT NULL,
                    audit_id UUID NOT NULL UNIQUE REFERENCES audit_events(id) ON DELETE RESTRICT,
                    PRIMARY KEY (default_revision, group_id, sequence),
                    CHECK (\(valueCheck))
                )
                """)
                .run()
            if postgres {
                try await Self.preparePostgres(on: sql)
            } else {
                try await Self.prepareSQLite(on: sql)
                try await InferenceConnectionCheckSchema.removeSQLiteInsertGuard(on: sql)
                try await InferenceConnectionCheckSchema.installSQLiteInsertGuard(on: sql, eligibilityAvailable: true)
            }
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            if transaction is any PostgresDatabase {
                try await sql.raw("LOCK TABLE inference_platform_default_eligibility IN ACCESS EXCLUSIVE MODE").run()
            }
            let history = try await sql.raw("SELECT audit_id FROM inference_platform_default_eligibility LIMIT 1").first()
            guard history == nil else { throw CreateInferenceConnections.RollbackError.retainedHistory }
            if !(transaction is any PostgresDatabase) {
                try await InferenceConnectionCheckSchema.removeSQLiteInsertGuard(on: sql)
            }
            try await transaction.schema("inference_platform_default_eligibility").delete()
            if transaction is any PostgresDatabase {
                try await sql.raw("DROP FUNCTION public.trove_guard_inference_default_eligibility()").run()
            } else {
                try await InferenceConnectionCheckSchema.installSQLiteInsertGuard(on: sql, eligibilityAvailable: false)
            }
        }
    }
}
