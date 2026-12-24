// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import SQLKit


/// Binds each credential request to one exact version and keeps its masked response for authorized retries.
struct CreateInferenceCredentialCommands: AsyncMigration {
    enum RollbackError: Error {
        case retainedHistory
    }

    private static let forbiddenUpdate: SQLQueryString = """
        NEW.id IS DISTINCT FROM OLD.id
        OR NEW.group_id IS DISTINCT FROM OLD.group_id
        OR NEW.connection_id IS DISTINCT FROM OLD.connection_id
        OR NEW.operation IS DISTINCT FROM OLD.operation
        OR NEW.target_id IS DISTINCT FROM OLD.target_id
        OR NEW.actor_issuer IS DISTINCT FROM OLD.actor_issuer
        OR NEW.actor_subject IS DISTINCT FROM OLD.actor_subject
        OR NEW.request_id IS DISTINCT FROM OLD.request_id
        OR NEW.revision_id IS DISTINCT FROM OLD.revision_id
        OR NEW.credential_selection_audit_id IS DISTINCT FROM OLD.credential_selection_audit_id
        OR NEW.key_id IS DISTINCT FROM OLD.key_id
        OR NEW.credential_mac IS DISTINCT FROM OLD.credential_mac
        OR (OLD.receipt IS NOT NULL AND NEW.receipt IS DISTINCT FROM OLD.receipt)
        OR (OLD.receipt IS NULL AND NEW.receipt IS NOT NULL AND NOT EXISTS (
            SELECT 1 FROM inference_credential_versions revision
            WHERE revision.id = NEW.revision_id AND revision.connection_id = NEW.connection_id AND revision.state = 'active'
        ))
        """

    private static let invalidInsert: SQLQueryString = """
        NEW.receipt IS NOT NULL OR NOT EXISTS (
            SELECT 1 FROM inference_connections connection
            WHERE connection.id = NEW.connection_id AND connection.group_id = NEW.group_id
                AND connection.disabled_at IS NULL AND connection.platform_assignment_id IS NULL
                AND connection.credential_selection_audit_id IS NOT DISTINCT FROM NEW.credential_selection_audit_id
        )
        """

    private static let postgresGuards: [SQLQueryString] = [
        """
        CREATE FUNCTION trove_guard_inference_credential_command() RETURNS trigger AS $$
        BEGIN
            IF TG_OP = 'INSERT' THEN
                IF \(invalidInsert) THEN
                    RAISE EXCEPTION 'Invalid inference credential command' USING ERRCODE = '23514';
                END IF;
            ELSIF \(forbiddenUpdate) THEN
                RAISE EXCEPTION 'Inference credential command history is immutable' USING ERRCODE = '23514';
            END IF;
            RETURN NEW;
        END;
        $$ LANGUAGE plpgsql
        """,
        """
        CREATE TRIGGER inference_credential_command_guard BEFORE INSERT OR UPDATE ON inference_credential_commands
        FOR EACH ROW EXECUTE FUNCTION trove_guard_inference_credential_command()
        """,
        """
        CREATE TRIGGER inference_credential_command_history BEFORE DELETE OR TRUNCATE ON inference_credential_commands
        FOR EACH STATEMENT EXECUTE FUNCTION trove_preserve_inference_history()
        """,
        "REVOKE ALL ON FUNCTION trove_guard_inference_credential_command() FROM PUBLIC"
    ]

    private static let sqliteGuards: [SQLQueryString] = [
        """
        CREATE TRIGGER inference_credential_command_insert BEFORE INSERT ON inference_credential_commands
        WHEN \(invalidInsert) OR EXISTS (
            SELECT 1 FROM inference_credential_commands previous
            WHERE previous.id = NEW.id OR previous.revision_id = NEW.revision_id
                OR (previous.group_id = NEW.group_id AND previous.actor_issuer = NEW.actor_issuer
                    AND previous.actor_subject = NEW.actor_subject AND previous.operation = NEW.operation
                    AND previous.target_id = NEW.target_id AND previous.request_id = NEW.request_id)
        )
        BEGIN SELECT RAISE(ABORT, 'Invalid inference credential command'); END
        """,
        """
        CREATE TRIGGER inference_credential_command_update BEFORE UPDATE ON inference_credential_commands
        WHEN \(forbiddenUpdate)
        BEGIN SELECT RAISE(ABORT, 'Inference credential command history is immutable'); END
        """,
        """
        CREATE TRIGGER inference_credential_command_history BEFORE DELETE ON inference_credential_commands
        BEGIN SELECT RAISE(ABORT, 'Inference credential command history must be retained'); END
        """
    ]

    private static func table(forPostgres: Bool) -> SQLQueryString {
        let binary: SQLQueryString = forPostgres ? "BYTEA" : "BLOB"
        let storage: SQLQueryString = forPostgres ? "" : "WITHOUT ROWID"
        let exactMAC: SQLQueryString = forPostgres ? "length(credential_mac) = 64" : "typeof(credential_mac) = 'blob' AND length(credential_mac) = 64"
        return """
        CREATE TABLE inference_credential_commands (
            id UUID PRIMARY KEY NOT NULL,
            group_id UUID NOT NULL REFERENCES groups(id) ON DELETE RESTRICT,
            connection_id UUID NOT NULL REFERENCES inference_connections(id) ON DELETE RESTRICT,
            operation TEXT NOT NULL CHECK (operation IN ('create', 'rotate')),
            target_id UUID NOT NULL,
            actor_issuer TEXT NOT NULL CHECK (length(actor_issuer) BETWEEN 1 AND 2048),
            actor_subject TEXT NOT NULL CHECK (length(actor_subject) BETWEEN 1 AND 255),
            request_id UUID NOT NULL,
            revision_id UUID NOT NULL UNIQUE,
            credential_selection_audit_id UUID REFERENCES audit_events(id) ON DELETE RESTRICT,
            key_id TEXT NOT NULL CHECK (length(key_id) BETWEEN 1 AND 64),
            credential_mac \(binary) NOT NULL CHECK (\(exactMAC)),
            receipt TEXT CHECK (receipt IS NULL OR length(receipt) BETWEEN 1 AND 16384),
            UNIQUE (group_id, actor_issuer, actor_subject, operation, target_id, request_id),
            CHECK ((operation = 'create' AND target_id = group_id) OR (operation = 'rotate' AND target_id = connection_id))
        ) \(storage)
        """
    }

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let postgres = transaction is any PostgresDatabase
            try await sql.raw(Self.table(forPostgres: postgres)).run()
            for statement in postgres ? Self.postgresGuards : Self.sqliteGuards {
                try await sql.raw(statement).run()
            }
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let postgres = transaction is any PostgresDatabase
            if postgres {
                try await sql.raw("LOCK TABLE inference_credential_commands IN ACCESS EXCLUSIVE MODE").run()
            }
            let command = try await sql.raw("SELECT id FROM inference_credential_commands LIMIT 1").first()
            guard command == nil else { throw RollbackError.retainedHistory }
            try await transaction.schema("inference_credential_commands").delete()
            if postgres {
                try await sql.raw("DROP FUNCTION trove_guard_inference_credential_command()").run()
            }
        }
    }
}
