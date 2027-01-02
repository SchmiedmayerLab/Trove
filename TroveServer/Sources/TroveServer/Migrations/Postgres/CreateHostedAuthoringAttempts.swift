// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import SQLKit


struct CreateHostedAuthoringAttempts: AsyncMigration {
    func prepare(on database: any Database) async throws {
        let postgres = database is any PostgresDatabase
        guard postgres || database is any SQLiteDatabase else { throw AuditError.unsupportedDatabase }
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            try await Self.createAllowanceTable(on: sql, postgres: postgres)
            try await Self.createTable(on: sql, postgres: postgres)
            try await Self.createIndexes(on: sql)
            try await InferenceLedgerSchema.install(on: sql, postgres: postgres)
            if postgres {
                try await Self.protectPostgres(on: sql)
            } else {
                try await Self.protectSQLite(on: sql)
            }
        }
    }

    func revert(on database: any Database) async throws {
        let postgres = database is any PostgresDatabase
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            if postgres {
                try await sql.raw("LOCK TABLE hosted_authoring_attempts, hosted_authoring_allowance_limits IN ACCESS EXCLUSIVE MODE").run()
            }
            let existing = try await sql.raw("SELECT 1 FROM hosted_authoring_attempts LIMIT 1").first()
            guard existing == nil else {
                throw HostedAuthoringUsage.Failure.unavailable
            }
            try await InferenceLedgerSchema.revert(on: sql, postgres: postgres)
            try await sql.raw("DROP TABLE hosted_authoring_attempts").run()
            let configured = try await sql.raw("SELECT 1 FROM hosted_authoring_allowance_limits LIMIT 1").first()
            guard configured == nil else { throw HostedAuthoringUsage.Failure.unavailable }
            try await sql.raw("DROP TABLE hosted_authoring_allowance_limits").run()
            if postgres {
                try await sql.raw("DROP FUNCTION trove_guard_hosted_authoring_attempt()").run()
                try await sql.raw("DROP FUNCTION trove_lock_hosted_authoring_allowance()").run()
            }
        }
    }
}


extension CreateHostedAuthoringAttempts {
    private static func createAllowanceTable(on sql: any SQLDatabase, postgres: Bool) async throws {
        let integer: SQLQueryString = postgres ? "BIGINT" : "INTEGER"
        let storage: SQLQueryString = postgres ? "" : "STRICT, WITHOUT ROWID"
        try await sql.raw("""
            CREATE TABLE hosted_authoring_allowance_limits (
                id TEXT PRIMARY KEY NOT NULL CHECK (length(id) BETWEEN 1 AND 120),
                daily_input \(integer) NOT NULL CHECK (daily_input BETWEEN 1 AND 2147483647),
                daily_output \(integer) NOT NULL CHECK (daily_output BETWEEN 1 AND 2147483647)
            ) \(storage)
            """)
            .run()
    }

    private static func createTable(on sql: any SQLDatabase, postgres: Bool) async throws {
        let uuidPattern = [8, 4, 4, 4, 12].map { String(repeating: "[0-9a-fA-F]", count: $0) }.joined(separator: "-")
        let requestCheck: SQLQueryString = postgres ? "" : "CHECK (length(CAST(request_id AS BLOB)) = 36 AND request_id GLOB \(literal: uuidPattern))"
        let requestCollation: SQLQueryString = postgres ? "" : "COLLATE NOCASE"
        let uuid: SQLQueryString = postgres ? "UUID" : "TEXT"
        let integer: SQLQueryString = postgres ? "BIGINT" : "INTEGER"
        let storage: SQLQueryString = postgres ? "" : "STRICT, WITHOUT ROWID"
        try await sql.raw("""
            CREATE TABLE hosted_authoring_attempts (
                audit_id \(uuid) PRIMARY KEY NOT NULL REFERENCES audit_events(id) ON DELETE RESTRICT,
                job_id \(uuid) NOT NULL REFERENCES authoring_jobs(id) ON DELETE RESTRICT,
                request_id \(uuid) \(requestCollation) NOT NULL \(requestCheck),
                component_id \(uuid) NOT NULL,
                source_digest TEXT NOT NULL CHECK (length(source_digest) = 64),
                passages_digest TEXT NOT NULL CHECK (length(passages_digest) = 64),
                questionnaire_digest TEXT NOT NULL CHECK (length(questionnaire_digest) = 64),
                previous_review_digest TEXT CHECK (length(previous_review_digest) = 64),
                approval_id \(uuid) NOT NULL REFERENCES inference_connection_approvals(id) ON DELETE RESTRICT,
                credential_id \(uuid) REFERENCES inference_credential_versions(id) ON DELETE RESTRICT,
                platform_assignment_id \(uuid) REFERENCES integration_credential_assignments(id) ON DELETE RESTRICT,
                platform_version_id \(uuid) REFERENCES integration_credential_versions(id) ON DELETE RESTRICT,
                credential_selection_audit_id \(uuid) REFERENCES audit_events(id) ON DELETE RESTRICT,
                route_id TEXT NOT NULL CHECK (length(route_id) BETWEEN 1 AND 120),
                route_generation \(integer) NOT NULL CHECK (route_generation > 0),
                allowance_id TEXT NOT NULL CHECK (length(allowance_id) BETWEEN 1 AND 120),
                reserved_at \(integer) NOT NULL CHECK (reserved_at >= 0),
                reserved_input \(integer) NOT NULL CHECK (reserved_input BETWEEN 1 AND 2147483647),
                reserved_output \(integer) NOT NULL CHECK (reserved_output BETWEEN 1 AND 2147483647),
                settlement_digest TEXT NOT NULL CHECK (length(settlement_digest) = 64),
                settled_at \(integer),
                outcome TEXT,
                measured_input \(integer),
                measured_output \(integer),
                UNIQUE (job_id, request_id),
                CHECK ((credential_id IS NOT NULL AND platform_assignment_id IS NULL AND platform_version_id IS NULL)
                    OR (credential_id IS NULL AND platform_assignment_id IS NOT NULL
                        AND platform_version_id IS NOT NULL AND credential_selection_audit_id IS NOT NULL)),
                CHECK ((settled_at IS NULL AND outcome IS NULL AND measured_input IS NULL AND measured_output IS NULL)
                    OR (settled_at IS NOT NULL AND settled_at >= reserved_at AND outcome IS NOT NULL
                        AND ((outcome = 'uncertain' AND COALESCE(measured_input, 0) >= 0 AND COALESCE(measured_output, 0) >= 0
                                AND ((measured_input IS NULL AND measured_output IS NULL)
                                    OR COALESCE(measured_input, 0) > reserved_input OR COALESCE(measured_output, 0) > reserved_output))
                            OR (measured_input IS NOT NULL AND measured_output IS NOT NULL AND (
                                (outcome = 'not_sent' AND measured_input = 0 AND measured_output = 0)
                                OR (outcome = 'measured' AND measured_input >= 0 AND measured_output >= 0))))))
            ) \(storage)
            """)
            .run()
    }

    private static func createIndexes(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE UNIQUE INDEX hosted_authoring_pending_job ON hosted_authoring_attempts (job_id) WHERE settled_at IS NULL OR outcome = 'uncertain'
            """)
            .run()
        try await sql.raw("""
            CREATE INDEX hosted_authoring_allowance_charge ON hosted_authoring_attempts (allowance_id, settled_at, reserved_at)
            """)
            .run()
    }

    private static func protectPostgres(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION trove_guard_hosted_authoring_attempt() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                IF TG_OP = 'INSERT' THEN
                    IF NEW.settled_at IS NULL THEN RETURN NEW; END IF;
                ELSIF TG_OP = 'UPDATE' THEN
                    IF OLD.settled_at IS NULL AND NEW.settled_at IS NOT NULL
                        AND (to_jsonb(NEW) - ARRAY['settlement_digest', 'settled_at', 'outcome', 'measured_input', 'measured_output'])
                            = (to_jsonb(OLD) - ARRAY['settlement_digest', 'settled_at', 'outcome', 'measured_input', 'measured_output'])
                    THEN RETURN NEW; END IF;
                END IF;
                RAISE EXCEPTION 'Invalid hosted authoring attempt transition' USING ERRCODE = '23514';
            END;
            $$
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER hosted_authoring_attempt_guard BEFORE INSERT OR UPDATE OR DELETE ON hosted_authoring_attempts
            FOR EACH ROW EXECUTE FUNCTION trove_guard_hosted_authoring_attempt()
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER hosted_authoring_attempt_truncate BEFORE TRUNCATE ON hosted_authoring_attempts
            FOR EACH STATEMENT EXECUTE FUNCTION trove_guard_hosted_authoring_attempt()
            """)
            .run()
        try await Self.protectAllowance(on: sql)
    }

    private static func protectAllowance(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION trove_lock_hosted_authoring_allowance() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                IF TG_OP = 'UPDATE' AND NEW.id IS DISTINCT FROM OLD.id THEN
                    RAISE EXCEPTION 'Hosted authoring allowance identity is immutable' USING ERRCODE = '23514';
                END IF;
                IF TG_OP = 'TRUNCATE' THEN
                    RAISE EXCEPTION 'Hosted authoring allowances cannot be truncated' USING ERRCODE = '23514';
                ELSIF TG_OP = 'DELETE' THEN
                    PERFORM pg_catalog.pg_advisory_xact_lock(
                        pg_catalog.hashtextextended('trove-hosted-authoring-budget:' || OLD.id, 0));
                    RETURN OLD;
                END IF;
                PERFORM pg_catalog.pg_advisory_xact_lock(
                    pg_catalog.hashtextextended('trove-hosted-authoring-budget:' || NEW.id, 0));
                RETURN NEW;
            END;
            $$
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER hosted_authoring_allowance_lock BEFORE INSERT OR UPDATE OR DELETE ON hosted_authoring_allowance_limits
            FOR EACH ROW EXECUTE FUNCTION trove_lock_hosted_authoring_allowance()
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER hosted_authoring_allowance_truncate BEFORE TRUNCATE ON hosted_authoring_allowance_limits
            FOR EACH STATEMENT EXECUTE FUNCTION trove_lock_hosted_authoring_allowance()
            """)
            .run()
        try await sql.raw("""
            REVOKE ALL ON FUNCTION trove_guard_hosted_authoring_attempt(), trove_lock_hosted_authoring_allowance() FROM PUBLIC
            """)
            .run()
    }
}


extension CreateHostedAuthoringAttempts {
    private static func protectSQLite(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE TRIGGER hosted_authoring_attempt_insert BEFORE INSERT ON hosted_authoring_attempts
            WHEN NEW.settled_at IS NOT NULL OR EXISTS (
                SELECT 1 FROM hosted_authoring_attempts
                WHERE audit_id = NEW.audit_id OR (job_id = NEW.job_id AND request_id = NEW.request_id)
                    OR (job_id = NEW.job_id AND (settled_at IS NULL OR outcome = 'uncertain'))
            )
            BEGIN SELECT RAISE(ABORT, 'Invalid hosted authoring attempt insert'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER hosted_authoring_attempt_update BEFORE UPDATE ON hosted_authoring_attempts
            WHEN OLD.settled_at IS NOT NULL OR NEW.settled_at IS NULL
                OR NEW.audit_id IS NOT OLD.audit_id OR NEW.job_id IS NOT OLD.job_id OR NEW.request_id IS NOT OLD.request_id
                OR NEW.component_id IS NOT OLD.component_id OR NEW.source_digest IS NOT OLD.source_digest
                OR NEW.passages_digest IS NOT OLD.passages_digest OR NEW.questionnaire_digest IS NOT OLD.questionnaire_digest
                OR NEW.previous_review_digest IS NOT OLD.previous_review_digest OR NEW.approval_id IS NOT OLD.approval_id
                OR NEW.platform_assignment_id IS NOT OLD.platform_assignment_id OR NEW.platform_version_id IS NOT OLD.platform_version_id
                OR NEW.credential_selection_audit_id IS NOT OLD.credential_selection_audit_id
                OR NEW.credential_id IS NOT OLD.credential_id OR NEW.route_id IS NOT OLD.route_id
                OR NEW.route_generation IS NOT OLD.route_generation OR NEW.allowance_id IS NOT OLD.allowance_id
                OR NEW.reserved_at IS NOT OLD.reserved_at OR NEW.reserved_input IS NOT OLD.reserved_input
                OR NEW.reserved_output IS NOT OLD.reserved_output
            BEGIN SELECT RAISE(ABORT, 'Invalid hosted authoring attempt update'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER hosted_authoring_attempt_delete BEFORE DELETE ON hosted_authoring_attempts
            BEGIN SELECT RAISE(ABORT, 'Hosted authoring attempts are retained'); END
            """)
            .run()
    }
}
