// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import SQLKit


/// The database keeps authorization and opaque version references. Secret bytes stay in the managed store.
struct CreateInferenceConnections: AsyncMigration {
    enum RollbackError: Error {
        case retainedHistory
    }
}


extension CreateInferenceConnections {
    private static let allowedCredentialTransition: SQLQueryString = """
        NEW.state = OLD.state
        OR (OLD.state = 'dispatching' AND NEW.state IN ('uncertain', 'confirmed', 'not-sent'))
        OR (OLD.state = 'uncertain' AND NEW.state = 'confirmed')
        OR (OLD.state = 'confirmed' AND NEW.state IN ('active', 'orphan'))
        OR (OLD.state = 'active' AND NEW.state = 'retired')
        """

    // The approval columns compared with <> are all NOT NULL.
    private static let forbiddenApprovalUpdate: SQLQueryString = """
        OLD.revoked_at IS NOT NULL OR NEW.revoked_at IS NULL
        OR NEW.id <> OLD.id OR NEW.connection_id <> OLD.connection_id
        OR NEW.route_generation <> OLD.route_generation OR NEW.route_revision <> OLD.route_revision
        OR NEW.purpose <> OLD.purpose
        OR NEW.evidence_sha256 <> OLD.evidence_sha256 OR NEW.principal_scope <> OLD.principal_scope
        OR NEW.valid_from <> OLD.valid_from OR NEW.valid_until <> OLD.valid_until
        """

    private static let matchingActivationAudit: SQLQueryString = """
        EXISTS (
            SELECT 1 FROM audit_events AS audit
            JOIN inference_connections AS connection ON connection.id = NEW.connection_id
            WHERE audit.id = NEW.activation_audit_id
                AND audit.scope_kind = 'group' AND audit.outcome = 'succeeded'
                AND audit.action = 'inference.credential.activated'
                AND audit.group_id = connection.group_id AND audit.target_id = connection.id
                AND audit.target_version = lower(CAST(NEW.id AS TEXT))
        )
        """

    private static let preselectedCredential: SQLQueryString = """
        NEW.platform_assignment_id IS NOT NULL OR NEW.platform_version_id IS NOT NULL
            OR NEW.credential_selection_audit_id IS NOT NULL
        """

    private static let changedCredentialSelection: SQLQueryString = """
        NEW.platform_assignment_id IS DISTINCT FROM OLD.platform_assignment_id
            OR NEW.platform_version_id IS DISTINCT FROM OLD.platform_version_id
            OR NEW.credential_selection_audit_id IS DISTINCT FROM OLD.credential_selection_audit_id
        """

    static let sqliteUUIDPattern = [8, 4, 4, 4, 12]
        .map { String(repeating: "[0-9a-fA-F]", count: $0) }
        .joined(separator: "-")
    private static func invalidCredentialSelection(postgres: Bool) -> SQLQueryString {
        let locks: SQLQueryString = postgres ? "FOR SHARE OF assignment, credential, version NOWAIT" : ""
        let collation: SQLQueryString = postgres ? "COLLATE \"C\"" : "COLLATE BINARY"
        let routeID: SQLQueryString = postgres ? "encode(convert_to(route.route_id, 'UTF8'), 'hex')" : "lower(hex(route.route_id))"
        let routeRevision: SQLQueryString = postgres ? "encode(convert_to(route.route_revision, 'UTF8'), 'hex')" : "lower(hex(route.route_revision))"
        return """
        (\(changedCredentialSelection)) AND (
            OLD.disabled_at IS NOT NULL OR NEW.disabled_at IS NOT NULL
            OR NEW.credential_selection_audit_id IS NOT DISTINCT FROM OLD.credential_selection_audit_id
            OR EXISTS (
                SELECT 1 FROM inference_credential_versions
                WHERE connection_id = NEW.id AND state IN ('dispatching', 'uncertain', 'confirmed')
            )
            OR NOT EXISTS (
                SELECT 1 FROM audit_events AS event
                JOIN inference_route_registrations AS route ON route.route_id \(collation) = NEW.route_id AND NOT route.retired
                LEFT JOIN inference_credential_versions AS team
                    ON NEW.platform_assignment_id IS NULL AND team.connection_id = NEW.id AND team.state = 'active'
                WHERE event.id = NEW.credential_selection_audit_id
                    AND event.action = 'inference.credential.selection.changed' AND event.outcome = 'succeeded'
                    AND event.scope_kind = 'group' AND event.group_id = NEW.group_id AND event.target_id = NEW.id
                    AND event.delegation_id IS NULL
                    AND event.target_version \(collation) =
                        COALESCE(lower(CAST(OLD.credential_selection_audit_id AS TEXT)), 'initial')
                        || '/' || COALESCE(lower(CAST(NEW.platform_assignment_id AS TEXT)), 'team')
                        || '/' || COALESCE(lower(CAST(NEW.platform_version_id AS TEXT)), lower(CAST(team.id AS TEXT)), 'none')
                        || '/' || \(routeID) || '/' || CAST(route.generation AS TEXT)
                        || '/' || \(routeRevision) || '/' || route.evidence_sha256
                    AND (NEW.platform_assignment_id IS NULL OR EXISTS (
                        SELECT 1 FROM integration_credential_assignments AS assignment
                        JOIN integration_credentials AS credential ON credential.id = assignment.credential_id
                        JOIN integration_credential_versions AS version ON version.credential_id = credential.id
                        WHERE assignment.id = NEW.platform_assignment_id AND assignment.group_id = NEW.group_id
                            AND assignment.revocation_audit_id IS NULL AND credential.owner_group_id IS NULL
                            AND credential.revocation_audit_id IS NULL AND version.id = NEW.platform_version_id AND version.state = 'active'
                            AND credential.adapter \(collation) = 'inference'
                            AND credential.operation \(collation) = 'questionnaire-authoring'
                            AND credential.target \(collation) = route.route_id
                            AND credential.target_revision \(collation) = CAST(route.generation AS TEXT) || ':' || route.evidence_sha256
                        \(locks)
                    ))
            )
        )
        """
    }
}


extension CreateInferenceConnections {
    private static let postgresGuards: [SQLQueryString] = [
        """
        ALTER TABLE inference_credential_versions ADD CONSTRAINT inference_credential_exact_version CHECK (
            secret_version IS NULL OR (
                secret_version BETWEEN 1 AND 9223372036854775807 AND secret_version = trunc(secret_version)
            )
        )
        """,
        """
        CREATE FUNCTION trove_guard_inference_connection() RETURNS trigger AS $$
        BEGIN
            IF TG_OP = 'INSERT' THEN
                IF \(preselectedCredential) THEN
                    RAISE EXCEPTION 'New inference connections cannot preselect credentials' USING ERRCODE = '23514';
                END IF;
                RETURN NEW;
            END IF;
            IF NEW.id IS DISTINCT FROM OLD.id OR NEW.group_id IS DISTINCT FROM OLD.group_id
                OR NEW.route_id IS DISTINCT FROM OLD.route_id
                OR NEW.default_revision IS DISTINCT FROM OLD.default_revision
                OR NEW.default_grant_sequence IS DISTINCT FROM OLD.default_grant_sequence THEN
                RAISE EXCEPTION 'Inference connection identity is immutable' USING ERRCODE = '23514';
            END IF;
            IF (\(changedCredentialSelection)) AND (
                pg_catalog.current_setting('transaction_isolation') <> 'read committed'
                OR NOT pg_catalog.pg_try_advisory_xact_lock_shared(
                    pg_catalog.hashtext('trove-inference-route-registration'), pg_catalog.hashtext(NEW.route_id COLLATE "C")
                )
            ) THEN
                RAISE EXCEPTION 'Inference credential selection requires a stable route' USING ERRCODE = '23514';
            END IF;
            IF \(invalidCredentialSelection(postgres: true)) THEN
                RAISE EXCEPTION 'Inference credential selection requires matching active authority and audit' USING ERRCODE = '23514';
            END IF;
            IF OLD.disabled_at IS NOT NULL AND NEW.disabled_at IS DISTINCT FROM OLD.disabled_at THEN
                RAISE EXCEPTION 'Inference connection disable is irreversible' USING ERRCODE = '23514';
            END IF;
            RETURN NEW;
        END;
        $$ LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp
        """,
        """
        CREATE FUNCTION trove_guard_inference_approval() RETURNS trigger AS $$
        BEGIN
            IF \(forbiddenApprovalUpdate) THEN
                RAISE EXCEPTION 'Inference approvals allow only initial revocation' USING ERRCODE = '23514';
            END IF;
            RETURN NEW;
        END;
        $$ LANGUAGE plpgsql
        """,
        """
        CREATE FUNCTION trove_guard_inference_credential() RETURNS trigger AS $$
        BEGIN
            IF TG_OP = 'INSERT' THEN
                IF NEW.state IS DISTINCT FROM 'dispatching' THEN
                    RAISE EXCEPTION 'Inference credential attempts must start dispatching' USING ERRCODE = '23514';
                END IF;
                RETURN NEW;
            END IF;

            IF NEW.id IS DISTINCT FROM OLD.id OR NEW.connection_id IS DISTINCT FROM OLD.connection_id
                OR NEW.secret_resource IS DISTINCT FROM OLD.secret_resource OR NEW.created_at IS DISTINCT FROM OLD.created_at
                OR (OLD.aws_secret_arn IS NOT NULL AND NEW.aws_secret_arn IS DISTINCT FROM OLD.aws_secret_arn)
                OR (OLD.aws_secret_version IS NOT NULL AND NEW.aws_secret_version IS DISTINCT FROM OLD.aws_secret_version)
                OR ((OLD.secret_version IS NOT NULL OR OLD.aws_secret_version IS NOT NULL) AND (
                    NEW.secret_version IS DISTINCT FROM OLD.secret_version OR NEW.last_four IS DISTINCT FROM OLD.last_four
                ))
                OR (OLD.aws_secret_arn IS NULL AND NEW.aws_secret_arn IS NOT NULL AND NEW.aws_secret_version IS NULL)
                OR (OLD.activation_audit_id IS NOT NULL AND NEW.activation_audit_id IS DISTINCT FROM OLD.activation_audit_id) THEN
                RAISE EXCEPTION 'Inference credential identity and confirmed evidence are immutable' USING ERRCODE = '23514';
            END IF;
            IF NOT (\(allowedCredentialTransition)) THEN
                RAISE EXCEPTION 'Invalid inference credential transition' USING ERRCODE = '23514';
            END IF;
            IF OLD.state = 'confirmed' AND NEW.state = 'active' AND NOT \(matchingActivationAudit) THEN
                RAISE EXCEPTION 'Inference credential activation requires a matching audit event' USING ERRCODE = '23514';
            END IF;
            RETURN NEW;
        END;
        $$ LANGUAGE plpgsql
        """,
        """
        CREATE FUNCTION trove_preserve_inference_history() RETURNS trigger AS $$
        BEGIN
            RAISE EXCEPTION 'Inference history must be retained' USING ERRCODE = '23514';
        END;
        $$ LANGUAGE plpgsql
        """,
        """
        CREATE TRIGGER inference_connection_identity BEFORE INSERT OR UPDATE ON inference_connections
        FOR EACH ROW EXECUTE FUNCTION trove_guard_inference_connection()
        """,
        """
        CREATE TRIGGER inference_approval_guard BEFORE UPDATE ON inference_connection_approvals
        FOR EACH ROW EXECUTE FUNCTION trove_guard_inference_approval()
        """,
        """
        CREATE TRIGGER inference_approval_history BEFORE DELETE OR TRUNCATE ON inference_connection_approvals
        FOR EACH STATEMENT EXECUTE FUNCTION trove_preserve_inference_history()
        """,
        """
        CREATE TRIGGER inference_credential_guard BEFORE INSERT OR UPDATE ON inference_credential_versions
        FOR EACH ROW EXECUTE FUNCTION trove_guard_inference_credential()
        """,
        """
        CREATE TRIGGER inference_credential_history BEFORE DELETE OR TRUNCATE ON inference_credential_versions
        FOR EACH STATEMENT EXECUTE FUNCTION trove_preserve_inference_history()
        """,
        """
        CREATE TRIGGER inference_connection_history BEFORE DELETE OR TRUNCATE ON inference_connections
        FOR EACH STATEMENT EXECUTE FUNCTION trove_preserve_inference_history()
        """,
        "REVOKE ALL ON FUNCTION trove_guard_inference_connection() FROM PUBLIC",
        "REVOKE ALL ON FUNCTION trove_guard_inference_approval() FROM PUBLIC",
        "REVOKE ALL ON FUNCTION trove_guard_inference_credential() FROM PUBLIC",
        "REVOKE ALL ON FUNCTION trove_preserve_inference_history() FROM PUBLIC"
    ]
}


extension CreateInferenceConnections {
    private static let sqliteGuards: [SQLQueryString] = [
        """
        CREATE TRIGGER inference_connection_identity BEFORE UPDATE ON inference_connections
        WHEN NEW.id IS NOT OLD.id OR NEW.group_id IS NOT OLD.group_id OR NEW.route_id IS NOT OLD.route_id
            OR NEW.default_revision IS NOT OLD.default_revision OR NEW.default_grant_sequence IS NOT OLD.default_grant_sequence
        BEGIN SELECT RAISE(ABORT, 'Inference connection identity is immutable'); END
        """,
        """
        CREATE TRIGGER inference_connection_initial_selection BEFORE INSERT ON inference_connections
        WHEN \(preselectedCredential)
        BEGIN SELECT RAISE(ABORT, 'New inference connections cannot preselect credentials'); END
        """,
        """
        CREATE TRIGGER inference_connection_credential_selection BEFORE UPDATE ON inference_connections
        WHEN \(invalidCredentialSelection(postgres: false))
        BEGIN SELECT RAISE(ABORT, 'Inference credential selection requires matching active authority and audit'); END
        """,
        """
        CREATE TRIGGER inference_connection_disable BEFORE UPDATE ON inference_connections
        WHEN OLD.disabled_at IS NOT NULL AND NEW.disabled_at IS NOT OLD.disabled_at
        BEGIN SELECT RAISE(ABORT, 'Inference connection disable is irreversible'); END
        """,
        """
        CREATE TRIGGER inference_connection_history BEFORE DELETE ON inference_connections
        BEGIN SELECT RAISE(ABORT, 'Inference connection history must be retained'); END
        """,
        """
        CREATE TRIGGER inference_connection_no_replacement BEFORE INSERT ON inference_connections
        WHEN EXISTS (SELECT 1 FROM inference_connections WHERE id = NEW.id)
        BEGIN SELECT RAISE(ABORT, 'Inference connection identity is immutable'); END
        """,
        """
        CREATE TRIGGER inference_approval_guard BEFORE UPDATE ON inference_connection_approvals
        WHEN \(forbiddenApprovalUpdate)
        BEGIN SELECT RAISE(ABORT, 'Inference approvals allow only initial revocation'); END
        """,
        """
        CREATE TRIGGER inference_approval_history BEFORE DELETE ON inference_connection_approvals
        BEGIN SELECT RAISE(ABORT, 'Inference approval history must be retained'); END
        """,
        """
        CREATE TRIGGER inference_approval_no_replacement BEFORE INSERT ON inference_connection_approvals
        WHEN EXISTS (SELECT 1 FROM inference_connection_approvals WHERE id = NEW.id)
        BEGIN SELECT RAISE(ABORT, 'Inference approval history must be retained'); END
        """,
        """
        CREATE TRIGGER inference_credential_initial_state BEFORE INSERT ON inference_credential_versions
        WHEN NEW.state IS NOT 'dispatching'
        BEGIN SELECT RAISE(ABORT, 'Inference credential attempts must start dispatching'); END
        """,
        """
        CREATE TRIGGER inference_credential_identity BEFORE UPDATE ON inference_credential_versions
        WHEN NEW.id COLLATE BINARY IS NOT OLD.id OR NEW.connection_id IS NOT OLD.connection_id
            OR NEW.secret_resource IS NOT OLD.secret_resource OR NEW.created_at IS NOT OLD.created_at
            OR (OLD.aws_secret_arn IS NOT NULL AND NEW.aws_secret_arn IS NOT OLD.aws_secret_arn)
            OR (OLD.aws_secret_version IS NOT NULL AND NEW.aws_secret_version IS NOT OLD.aws_secret_version)
            OR ((OLD.secret_version IS NOT NULL OR OLD.aws_secret_version IS NOT NULL) AND (
                NEW.secret_version IS NOT OLD.secret_version OR NEW.last_four IS NOT OLD.last_four
            ))
            OR (OLD.aws_secret_arn IS NULL AND NEW.aws_secret_arn IS NOT NULL AND NEW.aws_secret_version IS NULL)
            OR (OLD.activation_audit_id IS NOT NULL AND NEW.activation_audit_id IS NOT OLD.activation_audit_id)
            OR (NEW.secret_version IS NOT NULL AND typeof(NEW.secret_version) <> 'integer')
        BEGIN SELECT RAISE(ABORT, 'Inference credential evidence is immutable and version must be an integer'); END
        """,
        """
        CREATE TRIGGER inference_credential_transition BEFORE UPDATE ON inference_credential_versions
        WHEN NOT (\(allowedCredentialTransition))
        BEGIN SELECT RAISE(ABORT, 'Invalid inference credential transition'); END
        """,
        """
        CREATE TRIGGER inference_credential_activation BEFORE UPDATE ON inference_credential_versions
        WHEN OLD.state = 'confirmed' AND NEW.state = 'active' AND NOT \(matchingActivationAudit)
        BEGIN SELECT RAISE(ABORT, 'Inference credential activation requires a matching audit event'); END
        """,
        """
        CREATE TRIGGER inference_credential_history BEFORE DELETE ON inference_credential_versions
        BEGIN SELECT RAISE(ABORT, 'Inference credential history must be retained'); END
        """,
        sqlitePreventReplacement(isUpdate: false),
        sqlitePreventReplacement(isUpdate: true)
    ]
}


extension CreateInferenceConnections {
    private static func statements(forPostgres: Bool) -> [SQLQueryString] {
        let tableStorage: SQLQueryString = forPostgres ? "" : "WITHOUT ROWID"
        let defaultGrantSequenceCheck: SQLQueryString = forPostgres ? "" : "AND typeof(default_grant_sequence) = 'integer'"
        return [
            InferenceRouteRegistrationSchema.registrationTable(forPostgres: forPostgres, tableStorage: tableStorage),
            """
            CREATE TABLE inference_connections (
                id UUID PRIMARY KEY NOT NULL,
                group_id UUID NOT NULL REFERENCES groups(id) ON DELETE RESTRICT,
                label TEXT NOT NULL CHECK (length(label) BETWEEN 1 AND 120),
                route_id TEXT NOT NULL CHECK (length(route_id) BETWEEN 1 AND 120),
                default_revision UUID,
                default_grant_sequence BIGINT,
                disabled_at TIMESTAMP,
                platform_assignment_id UUID,
                platform_version_id UUID REFERENCES integration_credential_versions(id) ON DELETE RESTRICT,
                credential_selection_audit_id UUID UNIQUE REFERENCES audit_events(id) ON DELETE RESTRICT,
                FOREIGN KEY (platform_assignment_id, group_id)
                    REFERENCES integration_credential_assignments(id, group_id) ON DELETE RESTRICT,
                CHECK ((platform_assignment_id IS NULL) = (platform_version_id IS NULL)),
                CHECK (platform_assignment_id IS NULL OR credential_selection_audit_id IS NOT NULL),
                CHECK (
                    (default_revision IS NULL AND default_grant_sequence IS NULL)
                    OR (default_revision IS NOT NULL AND default_grant_sequence IS NOT NULL AND default_grant_sequence > 0
                        \(defaultGrantSequenceCheck))
                )
            ) \(tableStorage)
            """,
            approvalTable(forPostgres: forPostgres, tableStorage: tableStorage),
            credentialTable(forPostgres: forPostgres, tableStorage: tableStorage),
            """
            CREATE UNIQUE INDEX inference_credential_one_unresolved ON inference_credential_versions (connection_id)
            WHERE state IN ('dispatching', 'uncertain', 'confirmed')
            """,
            """
            CREATE UNIQUE INDEX inference_credential_one_active ON inference_credential_versions (connection_id)
            WHERE state = 'active'
            """
        ]
    }

    private static func approvalTable(forPostgres: Bool, tableStorage: SQLQueryString) -> SQLQueryString {
        let timestamp: SQLQueryString = forPostgres ? "TIMESTAMPTZ" : "TIMESTAMP"
        let generationType: SQLQueryString = forPostgres ? "BIGINT" : "BLOB"
        let approvalGenerationCheck: SQLQueryString = forPostgres ? "" : "AND typeof(route_generation) = 'integer'"
        let principalScopeCheck: SQLQueryString = forPostgres ? "AND principal_scope IS JSON ARRAY" : """
            AND typeof(principal_scope) = 'text' AND instr(principal_scope, char(0)) = 0
            AND CASE WHEN json_valid(principal_scope) THEN json_type(principal_scope) = 'array' ELSE FALSE END
            """
        return """
        CREATE TABLE inference_connection_approvals (
            id UUID PRIMARY KEY NOT NULL,
            connection_id UUID NOT NULL REFERENCES inference_connections(id) ON DELETE RESTRICT,
            route_generation \(generationType) NOT NULL CHECK (route_generation > 0 \(approvalGenerationCheck)),
            route_revision TEXT NOT NULL CHECK (length(route_revision) BETWEEN 1 AND 128),
            purpose TEXT NOT NULL CHECK (purpose = 'questionnaire-authoring'),
            evidence_sha256 TEXT NOT NULL CHECK (length(evidence_sha256) = 64),
            principal_scope TEXT NOT NULL CHECK (length(principal_scope) BETWEEN 1 AND 16384 \(principalScopeCheck)),
            valid_from \(timestamp) NOT NULL,
            valid_until \(timestamp) NOT NULL,
            revoked_at \(timestamp),
            CHECK (valid_from < valid_until)
        ) \(tableStorage)
        """
    }


    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let isPostgres = transaction is any PostgresDatabase
            let guards = isPostgres ? Self.postgresGuards : Self.sqliteGuards
            let routeGuards = isPostgres
                ? InferenceRouteRegistrationSchema.postgresRouteGuards : InferenceRouteRegistrationSchema.sqliteRouteGuards
            for statement in Self.statements(forPostgres: isPostgres) + guards + routeGuards {
                try await sql.raw(statement).run()
            }
            try await InferenceConnectionCheckSchema.prepare(on: sql, isPostgres: isPostgres)
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let isPostgres = transaction is any PostgresDatabase
            if isPostgres {
                try await sql.raw("""
                    LOCK TABLE inference_connections, inference_route_registrations IN ACCESS EXCLUSIVE MODE
                    """)
                    .run()
            }
            let existing = try await sql.raw("SELECT id FROM inference_connections LIMIT 1").first()
            let registration = try await sql.raw("SELECT route_id FROM inference_route_registrations LIMIT 1").first()
            guard existing == nil, registration == nil else { throw RollbackError.retainedHistory }
            try await InferenceConnectionCheckSchema.revert(on: sql, isPostgres: isPostgres)
            try await transaction.schema("inference_credential_versions").delete()
            try await transaction.schema("inference_connection_approvals").delete()
            try await transaction.schema("inference_connections").delete()
            try await transaction.schema("inference_route_registrations").delete()
            if isPostgres {
                try await sql.raw("DROP FUNCTION trove_require_inference_approval_registration()").run()
                try await sql.raw("DROP FUNCTION trove_guard_inference_route_registration()").run()
                try await sql.raw("DROP FUNCTION trove_guard_inference_credential()").run()
                try await sql.raw("DROP FUNCTION trove_guard_inference_approval()").run()
                try await sql.raw("DROP FUNCTION trove_guard_inference_connection()").run()
                try await sql.raw("DROP FUNCTION trove_preserve_inference_history()").run()
            }
        }
    }
}
