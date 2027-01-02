// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import SQLKit


/// Persists credential custody and grants. Integration adapters own the interpretation of reviewed targets.
struct CreateIntegrationCredentials: AsyncMigration {
    enum RollbackError: Error {
        case retainedHistory
    }

    private struct Guard {
        let table: String
        let insert: SQLQueryString
        let update: SQLQueryString
    }

    private static let sqliteUUIDPattern = [8, 4, 4, 4, 12]
        .map { String(repeating: "[0-9a-fA-F]", count: $0) }
        .joined(separator: "-")

    private static let retirementReplacement: SQLQueryString = """
        SELECT replacement.id FROM integration_credential_versions AS replacement
        JOIN integration_credentials AS credential ON credential.id = replacement.credential_id
        WHERE replacement.credential_id = OLD.credential_id AND replacement.state = 'confirmed'
            AND credential.revocation_audit_id IS NULL AND \(activationAudit(
                id: "NEW.retirement_audit_id", version: "replacement.id"
            ))
        """

    private static let promoteReplacement: SQLQueryString = """
        UPDATE integration_credential_versions SET state = 'active', activation_audit_id = NEW.retirement_audit_id
        WHERE id IN (\(retirementReplacement))
        """

    private static var guards: [Guard] {
        let created = ownerAudit(
            id: "NEW.creation_audit_id",
            credential: "NEW.id",
            owner: "NEW.owner_group_id",
            version: "NULL",
            actions: (.integrationCredentialCreated, .platformIntegrationCredentialCreated)
        )
        let revoked = ownerAudit(
            id: "NEW.revocation_audit_id",
            credential: "NEW.id",
            owner: "NEW.owner_group_id",
            version: reviewedRevocationVersions,
            actions: (.integrationCredentialRevoked, .platformIntegrationCredentialRevoked)
        )
        let activated = activationAudit(id: "NEW.activation_audit_id", version: "NEW.id")
        return [
            .init(
                table: "integration_credentials",
                insert: """
                    NEW.revocation_audit_id IS NULL AND \(created)
                        AND NOT EXISTS (SELECT 1 FROM integration_credentials AS prior WHERE prior.id = NEW.id)
                    """,
                update: """
                    NEW.id = OLD.id AND NEW.owner_group_id IS NOT DISTINCT FROM OLD.owner_group_id
                        AND NEW.adapter = OLD.adapter AND NEW.target = OLD.target AND NEW.target_revision = OLD.target_revision
                        AND NEW.operation = OLD.operation AND NEW.label = OLD.label AND NEW.creation_audit_id = OLD.creation_audit_id
                        AND OLD.revocation_audit_id IS NULL AND \(revoked)
                    """
            ),
            .init(
                table: "integration_credential_versions",
                insert: """
                    NEW.state = 'dispatching' AND NOT EXISTS (
                        SELECT 1 FROM integration_credential_versions AS prior
                        WHERE prior.id = NEW.id OR (
                            prior.credential_id = NEW.credential_id AND prior.state IN ('dispatching', 'uncertain', 'confirmed')
                        )
                    ) AND EXISTS (
                        SELECT 1 FROM integration_credentials AS credential
                        WHERE credential.id = NEW.credential_id AND credential.revocation_audit_id IS NULL
                            AND (credential.owner_group_id IS NOT NULL OR credential.adapter <> 'inference'
                                OR credential.operation <> 'questionnaire-authoring'
                                OR (NEW.key_id IS NOT NULL AND NEW.credential_mac IS NOT NULL))
                    )
                    """,
                update: """
                    NEW.id = OLD.id AND NEW.credential_id = OLD.credential_id AND NEW.secret_resource = OLD.secret_resource
                        AND NEW.key_id IS NOT DISTINCT FROM OLD.key_id AND NEW.credential_mac IS NOT DISTINCT FROM OLD.credential_mac
                        AND NEW.carried_from_credential_id IS NOT DISTINCT FROM OLD.carried_from_credential_id
                        AND (OLD.secret_version IS NULL OR (
                            NEW.secret_version IS NOT DISTINCT FROM OLD.secret_version AND NEW.secret_arn IS NOT DISTINCT FROM OLD.secret_arn
                        ))
                        AND (OLD.activation_audit_id IS NULL OR NEW.activation_audit_id IS NOT DISTINCT FROM OLD.activation_audit_id)
                        AND NOT EXISTS (
                            SELECT 1 FROM integration_credential_versions AS prior
                            WHERE prior.id <> OLD.id AND (
                                (prior.credential_id = NEW.credential_id AND prior.secret_arn IS NOT NULL AND NEW.secret_version IS NOT NULL
                                    AND (prior.secret_resource IS DISTINCT FROM NEW.secret_resource
                                        OR prior.secret_arn IS DISTINCT FROM NEW.secret_arn))
                                OR (prior.secret_resource = NEW.secret_resource AND prior.secret_version = NEW.secret_version)
                                OR prior.activation_audit_id = NEW.activation_audit_id
                                OR (NEW.state = 'active' AND prior.credential_id = NEW.credential_id AND prior.state = 'active')
                            )
                        )
                        AND (
                            (OLD.state = 'dispatching' AND NEW.state IN ('aborted', 'uncertain', 'confirmed'))
                            OR (OLD.state = 'uncertain' AND NEW.state = 'confirmed')
                            OR (OLD.state = 'confirmed' AND NEW.state = 'orphan')
                            OR (OLD.state = 'active' AND NEW.state = 'retired' AND EXISTS (\(retirementReplacement)))
                            OR (OLD.state = 'confirmed' AND NEW.state = 'active' AND EXISTS (
                                SELECT 1 FROM integration_credentials AS credential
                                WHERE credential.id = NEW.credential_id AND credential.revocation_audit_id IS NULL AND \(activated)
                            ))
                        )
                    """
            ),
            .init(
                table: "integration_credential_assignments",
                insert: """
                    NEW.revocation_audit_id IS NULL AND \(assignmentAudit(id: "NEW.grant_audit_id", action: .integrationCredentialAssigned))
                        AND NOT EXISTS (
                            SELECT 1 FROM integration_credential_assignments AS prior
                            WHERE prior.id = NEW.id OR (
                                prior.credential_id = NEW.credential_id AND prior.group_id = NEW.group_id AND prior.revocation_audit_id IS NULL
                            )
                        )
                        AND EXISTS (
                            SELECT 1 FROM integration_credentials AS credential
                            WHERE credential.id = NEW.credential_id
                                AND credential.owner_group_id IS NULL AND credential.revocation_audit_id IS NULL
                        )
                    """,
                update: """
                    NEW.id = OLD.id AND NEW.credential_id = OLD.credential_id AND NEW.group_id = OLD.group_id
                        AND NEW.grant_audit_id = OLD.grant_audit_id AND OLD.revocation_audit_id IS NULL
                        AND \(assignmentAudit(id: "NEW.revocation_audit_id", action: .integrationCredentialAssignmentRevoked))
                    """
            )
        ]
    }

    private static func tables(postgres: Bool) -> [SQLQueryString] { // swiftlint:disable:this function_body_length
        let identifier: SQLQueryString = postgres ? "UUID PRIMARY KEY NOT NULL" : """
            TEXT COLLATE NOCASE PRIMARY KEY NOT NULL
            CHECK (instr(id, char(0)) = 0 AND id GLOB \(literal: sqliteUUIDPattern))
            """
        let secretVersion: SQLQueryString = postgres ? #"""
            TEXT COLLATE "C" CHECK (length(secret_version) BETWEEN 1 AND 64 AND secret_version !~ '[^A-Za-z0-9_-]')
            """# : """
            BLOB CHECK (secret_version IS NULL OR (
                typeof(secret_version) = 'text' AND instr(secret_version, char(0)) = 0
                AND length(secret_version) BETWEEN 1 AND 64 AND secret_version NOT GLOB '*[^A-Za-z0-9_-]*'
            ))
            """
        let binary: SQLQueryString = postgres ? "BYTEA" : "BLOB"
        let exactMAC: SQLQueryString = postgres ? "length(credential_mac) = 32" : "typeof(credential_mac) = 'blob' AND length(credential_mac) = 32"
        let credentialKey: SQLQueryString = postgres ? "UUID" : "TEXT COLLATE NOCASE"
        let tableOptions: SQLQueryString = postgres ? "" : " WITHOUT ROWID"
        let targetText: SQLQueryString = postgres ? "" : """
            , CHECK (typeof(adapter) = 'text' AND instr(adapter, char(0)) = 0
                AND typeof(target) = 'text' AND instr(target, char(0)) = 0
                AND typeof(target_revision) = 'text' AND instr(target_revision, char(0)) = 0
                AND typeof(operation) = 'text' AND instr(operation, char(0)) = 0
                AND typeof(label) = 'text' AND instr(label, char(0)) = 0)
            """
        let resourceText: SQLQueryString = postgres ? "" : """
            , CHECK (typeof(secret_resource) = 'text' AND instr(secret_resource, char(0)) = 0)
            """
        return [
            """
            CREATE TABLE integration_credentials (
                id \(identifier),
                owner_group_id UUID REFERENCES groups(id) ON DELETE RESTRICT,
                adapter TEXT NOT NULL CHECK (length(adapter) BETWEEN 1 AND 120),
                target TEXT NOT NULL CHECK (length(target) BETWEEN 1 AND 255),
                target_revision TEXT NOT NULL CHECK (length(target_revision) BETWEEN 1 AND 255),
                operation TEXT NOT NULL CHECK (length(operation) BETWEEN 1 AND 120),
                label TEXT NOT NULL CHECK (length(label) BETWEEN 1 AND 120),
                creation_audit_id UUID NOT NULL UNIQUE REFERENCES audit_events(id) ON DELETE RESTRICT,
                revocation_audit_id UUID UNIQUE REFERENCES audit_events(id) ON DELETE RESTRICT
                \(targetText)
            )\(tableOptions)
            """,
            """
            CREATE TABLE integration_credential_versions (
                id \(identifier),
                credential_id \(credentialKey) NOT NULL REFERENCES integration_credentials(id) ON DELETE RESTRICT,
                secret_resource TEXT NOT NULL CHECK (length(secret_resource) BETWEEN 1 AND 512),
                secret_version \(secretVersion),
                secret_arn TEXT CHECK (length(secret_arn) BETWEEN 1 AND 512),
                state TEXT NOT NULL CHECK (state IN ('dispatching', 'aborted', 'uncertain', 'confirmed', 'active', 'retired', 'orphan')),
                activation_audit_id UUID UNIQUE REFERENCES audit_events(id) ON DELETE RESTRICT,
                retirement_audit_id UUID UNIQUE REFERENCES audit_events(id) ON DELETE RESTRICT,
                key_id TEXT CHECK (length(key_id) BETWEEN 1 AND 64),
                credential_mac \(binary) CHECK (credential_mac IS NULL OR (\(exactMAC))),
                carried_from_credential_id \(credentialKey) REFERENCES integration_credentials(id) ON DELETE RESTRICT,
                UNIQUE (secret_resource, secret_version),
                CHECK ((key_id IS NULL) = (credential_mac IS NULL)),
                CHECK ((state IN ('dispatching', 'aborted', 'uncertain')) = (secret_version IS NULL)),
                CHECK ((state IN ('active', 'retired')) = (activation_audit_id IS NOT NULL)),
                CHECK ((state = 'retired') = (retirement_audit_id IS NOT NULL)),
                CHECK ((secret_arn IS NOT NULL) = (secret_version IS NOT NULL AND secret_resource LIKE 'aws-secrets-manager/%'))
                \(resourceText)
            )\(tableOptions)
            """,
            """
            CREATE TABLE integration_credential_assignments (
                id \(identifier),
                credential_id \(credentialKey) NOT NULL REFERENCES integration_credentials(id) ON DELETE RESTRICT,
                group_id UUID NOT NULL REFERENCES groups(id) ON DELETE RESTRICT,
                grant_audit_id UUID NOT NULL UNIQUE REFERENCES audit_events(id) ON DELETE RESTRICT,
                revocation_audit_id UUID UNIQUE REFERENCES audit_events(id) ON DELETE RESTRICT,
                UNIQUE (id, group_id)
            )\(tableOptions)
            """,
            """
            CREATE UNIQUE INDEX integration_credential_active_version
                ON integration_credential_versions(credential_id) WHERE state = 'active'
            """,
            """
            CREATE UNIQUE INDEX integration_credential_pending_version
                ON integration_credential_versions(credential_id) WHERE state IN ('dispatching', 'uncertain', 'confirmed')
            """,
            """
            CREATE INDEX integration_credential_carried_version
                ON integration_credential_versions(carried_from_credential_id) WHERE carried_from_credential_id IS NOT NULL
            """,
            """
            CREATE UNIQUE INDEX integration_credential_active_assignment
                ON integration_credential_assignments(group_id, credential_id) WHERE revocation_audit_id IS NULL
            """
        ]
    }

    private static func activationAudit(id: SQLQueryString, version: SQLQueryString) -> SQLQueryString {
        ownerAudit(
            id: id,
            credential: "credential.id",
            owner: "credential.owner_group_id",
            version: "lower(CAST(\(version) AS TEXT))",
            actions: (.integrationCredentialActivated, .platformIntegrationCredentialActivated)
        )
    }

    private static func ownerAudit(
        id: SQLQueryString,
        credential: SQLQueryString,
        owner: SQLQueryString,
        version: SQLQueryString,
        actions: (group: AuditEvent.Action, platform: AuditEvent.Action)
    ) -> SQLQueryString {
        """
        EXISTS (
            SELECT 1 FROM audit_events AS audit
            WHERE audit.id = \(id) AND audit.target_id = \(credential)
                AND audit.target_version IS NOT DISTINCT FROM \(version) AND audit.outcome = 'succeeded'
                AND (
                    (\(owner) IS NULL AND audit.scope_kind = 'platform' AND audit.action = \(literal: actions.platform.rawValue))
                    OR (audit.scope_kind = 'group' AND audit.group_id = \(owner) AND audit.action = \(literal: actions.group.rawValue))
                )
        )
        """
    }
}


extension CreateIntegrationCredentials {
    private static let reviewedRevocationVersions: SQLQueryString = """
        CASE WHEN NEW.owner_group_id IS NULL THEN
            COALESCE((
                SELECT lower(CAST(active.id AS TEXT)) FROM integration_credential_versions AS active
                WHERE active.credential_id = NEW.id AND active.state = 'active'
            ), '-') || '/' || COALESCE((
                SELECT lower(CAST(pending.id AS TEXT)) FROM integration_credential_versions AS pending
                WHERE pending.credential_id = NEW.id AND pending.state IN ('dispatching', 'uncertain', 'confirmed')
            ), '-')
        ELSE NULL END
        """

    private static let rotationTrigger = "integration_credential_rotation"

    private static let postgresRotation: SQLQueryString = """
        IF TG_WHEN = 'AFTER' THEN
            IF NEW.state = 'retired' THEN
                \(promoteReplacement);
                IF NOT FOUND THEN
                    RAISE EXCEPTION 'Integration credential replacement was not activated' USING ERRCODE = '23514';
                END IF;
            END IF;
            RETURN NULL;
        END IF;
        """

    private static func assignmentAudit(id: SQLQueryString, action: AuditEvent.Action) -> SQLQueryString {
        """
        EXISTS (
            SELECT 1 FROM audit_events AS audit
            WHERE audit.id = \(id) AND audit.scope_kind = 'platform' AND audit.outcome = 'succeeded'
                AND audit.action = \(literal: action.rawValue) AND audit.target_id = NEW.id
                AND audit.target_version = lower(CAST(NEW.credential_id AS TEXT)) || '/' || lower(CAST(NEW.group_id AS TEXT))
        )
        """
    }

    private static func installPostgres(_ guardRule: Guard, on sql: any SQLDatabase) async throws {
        let table = guardRule.table
        let function = "trove_guard_\(table)"
        let ownerLock: SQLQueryString = table == "integration_credentials" ? "" : """
            PERFORM 1 FROM integration_credentials WHERE id = NEW.credential_id FOR UPDATE NOWAIT;
            """
        let rotation = table == "integration_credential_versions" ? postgresRotation : ""
        try await sql.raw("""
            CREATE FUNCTION public.\(ident: function)() RETURNS trigger
            SET search_path = pg_catalog, public, pg_temp AS $$
            BEGIN
                IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
                    RAISE EXCEPTION 'Integration credential history is retained' USING ERRCODE = '23514';
                END IF;
                IF pg_catalog.current_setting('transaction_isolation') <> 'read committed' THEN
                    RAISE EXCEPTION 'Integration credential changes require read committed isolation' USING ERRCODE = '23514';
                END IF;
                \(rotation)
                \(ownerLock)
                IF TG_OP = 'INSERT' THEN
                    IF COALESCE((\(guardRule.insert)), FALSE) THEN RETURN NEW; END IF;
                ELSIF COALESCE((\(guardRule.update)), FALSE) THEN
                    RETURN NEW;
                END IF;
                RAISE EXCEPTION 'Invalid integration credential transition' USING ERRCODE = '23514';
            END;
            $$ LANGUAGE plpgsql
            """)
            .run()
        if table == "integration_credential_versions" {
            try await sql.raw("""
                CREATE TRIGGER \(ident: rotationTrigger) AFTER UPDATE ON public.\(ident: table)
                FOR EACH ROW EXECUTE FUNCTION public.\(ident: function)()
                """)
                .run()
        }
        try await sql.raw("REVOKE ALL ON FUNCTION public.\(ident: function)() FROM PUBLIC").run()
        try await sql.raw("""
            CREATE TRIGGER integration_credential_transition BEFORE INSERT OR UPDATE OR DELETE ON public.\(ident: table)
            FOR EACH ROW EXECUTE FUNCTION public.\(ident: function)()
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER integration_credential_truncate BEFORE TRUNCATE ON public.\(ident: table)
            FOR EACH STATEMENT EXECUTE FUNCTION public.\(ident: function)()
            """)
            .run()
    }

    private static func installSQLite(_ guardRule: Guard, on sql: any SQLDatabase) async throws {
        let table = guardRule.table
        let stableCredentialKey: SQLQueryString = table == "integration_credentials"
            ? ""
            : "AND NEW.credential_id COLLATE BINARY = OLD.credential_id COLLATE BINARY"
        try await sql.raw("""
            CREATE TRIGGER \(ident: table + "_insert") BEFORE INSERT ON \(ident: table)
            WHEN NOT COALESCE((\(guardRule.insert)), FALSE)
            BEGIN SELECT RAISE(ABORT, 'Invalid integration credential insertion'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER \(ident: table + "_update") BEFORE UPDATE ON \(ident: table)
            WHEN NOT COALESCE((
                NEW.id COLLATE BINARY = OLD.id COLLATE BINARY \(stableCredentialKey) AND \(guardRule.update)
            ), FALSE)
            BEGIN SELECT RAISE(ABORT, 'Invalid integration credential transition'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER \(ident: table + "_delete") BEFORE DELETE ON \(ident: table)
            BEGIN SELECT RAISE(ABORT, 'Integration credential history is retained'); END
            """)
            .run()
        if table == "integration_credential_versions" {
            try await sql.raw("""
                CREATE TRIGGER \(ident: rotationTrigger) AFTER UPDATE ON \(ident: table) WHEN NEW.state = 'retired'
                BEGIN
                    \(promoteReplacement);
                    SELECT RAISE(ABORT, 'Integration credential replacement was not activated') WHERE changes() <> 1;
                END
                """)
                .run()
        }
    }
}


extension CreateIntegrationCredentials {
    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let postgres = transaction is any PostgresDatabase
            for statement in Self.tables(postgres: postgres) {
                try await sql.raw(statement).run()
            }
            for guardRule in Self.guards {
                if postgres {
                    try await Self.installPostgres(guardRule, on: sql)
                } else {
                    try await Self.installSQLite(guardRule, on: sql)
                }
            }
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let postgres = transaction is any PostgresDatabase
            if postgres {
                try await sql.raw("""
                    LOCK TABLE integration_credentials, integration_credential_versions, integration_credential_assignments
                    IN ACCESS EXCLUSIVE MODE
                    """)
                    .run()
            }
            let history = try await sql.raw("SELECT id FROM integration_credentials LIMIT 1").first()
            guard history == nil else { throw RollbackError.retainedHistory }
            for rule in Self.guards.reversed() {
                try await transaction.schema(rule.table).delete()
                if postgres {
                    try await sql.raw("DROP FUNCTION public.\(ident: "trove_guard_" + rule.table)()").run()
                }
            }
        }
    }
}
