// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit


enum InferenceConnectionCheckSchema {
    struct AuditRoute {
        let id: String
        let generation: Int64
        let revision: String
        let evidenceSHA256: String
        let allowanceID: String
    }

    private static let minimumIntervalSeconds = 60
    /// Seconds after its reservation in which a check may be sent.
    private static let checkDispatchWindowSeconds = 60
    /// Seconds after its reservation in which a check without a known outcome blocks further checks of its allowance.
    static let unknownOutcomeBlockSeconds = 600

    // Round down and block through the cutoff second so rounding cannot shorten the interval.
    private static let postgresClock: SQLQueryString = "FLOOR(EXTRACT(EPOCH FROM statement_timestamp()))::BIGINT"
    private static let sqliteClock: SQLQueryString = "CAST(strftime('%s', 'now') AS BIGINT)"

    private static let postgresGuards: [SQLQueryString] = [
        """
        CREATE FUNCTION trove_guard_inference_connection_check() RETURNS trigger AS $$
        BEGIN
            IF TG_OP = 'INSERT' THEN
                IF pg_catalog.current_setting('transaction_isolation') <> 'read committed' THEN
                    RAISE EXCEPTION 'Inference check requires read committed isolation' USING ERRCODE = '23514';
                END IF;
                PERFORM pg_catalog.pg_advisory_xact_lock_shared(
                    pg_catalog.hashtext('trove-inference-route-registration'), pg_catalog.hashtext(NEW.route_id COLLATE "C")
                );
                IF NEW.platform_assignment_id IS NOT NULL THEN
                    -- Match the application order. Eligibility writers take FOR UPDATE on this row.
                    PERFORM 1 FROM inference_platform_default WHERE singleton = 1 FOR SHARE;
                END IF;
                PERFORM \(postgresAllowanceLock(allowanceID: "NEW.upstream_allowance_id"));
                IF \(invalidInsert(now: postgresClock, postgres: true)) THEN
                    RAISE EXCEPTION 'Inference check requires the matching audit and available upstream allowance' USING ERRCODE = '23514';
                END IF;
            ELSIF \(invalidUpdate(now: postgresClock)) THEN
                RAISE EXCEPTION 'Inference check evidence allows one settlement' USING ERRCODE = '23514';
            END IF;
            RETURN NEW;
        END;
        $$ LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp
        """,
        """
        CREATE TRIGGER inference_check_guard BEFORE INSERT OR UPDATE ON inference_connection_check_attempts
        FOR EACH ROW EXECUTE FUNCTION trove_guard_inference_connection_check()
        """,
        """
        CREATE TRIGGER inference_check_history BEFORE DELETE OR TRUNCATE ON inference_connection_check_attempts
        FOR EACH STATEMENT EXECUTE FUNCTION trove_preserve_inference_history()
        """,
        "REVOKE ALL ON FUNCTION trove_guard_inference_connection_check() FROM PUBLIC"
    ]

    private static let sqliteGuards: [SQLQueryString] = [
        """
        CREATE TRIGGER inference_check_update BEFORE UPDATE ON inference_connection_check_attempts
        WHEN \(invalidUpdate(now: sqliteClock))
        BEGIN SELECT RAISE(ABORT, 'Inference check evidence allows one settlement'); END
        """,
        """
        CREATE TRIGGER inference_check_history BEFORE DELETE ON inference_connection_check_attempts
        BEGIN SELECT RAISE(ABORT, 'Inference check history must be retained'); END
        """
    ]

    static func installSQLiteInsertGuard(on sql: any SQLDatabase, eligibilityAvailable: Bool) async throws {
        // Without an eligibility table SQLite cannot prepare the normal guard's query.
        let condition: SQLQueryString = eligibilityAvailable ? """
            WHEN \(invalidInsert(now: sqliteClock, postgres: false))
                OR EXISTS (SELECT 1 FROM inference_connection_check_attempts WHERE audit_id = NEW.audit_id)
            """ : ""
        try await sql.raw("""
            CREATE TRIGGER inference_check_insert BEFORE INSERT ON inference_connection_check_attempts
            \(condition)
            BEGIN SELECT RAISE(ABORT, 'Inference check requires a new audit and available upstream allowance'); END
            """)
            .run()
    }

    static func removeSQLiteInsertGuard(on sql: any SQLDatabase) async throws {
        try await sql.raw("DROP TRIGGER inference_check_insert").run()
    }

    static func auditBinding(
        credential: UUID, route: AuditRoute, proof: LedgerSettlementProof, selectionID: UUID? = nil, assignmentID: UUID? = nil
    ) -> String {
        func hex(_ text: String) -> String { text.utf8.map { String(format: "%02x", $0) }.joined() }
        let fields = [
            credential.uuidString.lowercased(), hex(route.id), String(route.generation),
            hex(route.revision), route.evidenceSHA256, route.allowanceID, String(InferenceConnectionCheck.inputTokenLimit),
            String(InferenceConnectionCheck.outputTokenLimit), proof.digest
        ]
        return fields.joined(separator: "/") + InferenceLedgerSchema.selectionAuditSuffix(selectionID, assignmentID: assignmentID)
    }

    private static func matchingDefaultEligibility(collation: SQLQueryString) -> SQLQueryString {
        """
        EXISTS (
            SELECT 1 FROM inference_platform_default AS settings WHERE settings.singleton = 1 AND (
                (settings.route_id \(collation) IS DISTINCT FROM NEW.route_id AND connection.default_revision IS NULL)
                OR (settings.route_id \(collation) = NEW.route_id AND settings.route_generation = NEW.route_generation
                    AND settings.revision = connection.default_revision AND (
                        SELECT eligibility.eligible AND eligibility.sequence = connection.default_grant_sequence
                        FROM inference_platform_default_eligibility AS eligibility
                        WHERE eligibility.default_revision = settings.revision AND eligibility.group_id = connection.group_id
                        ORDER BY eligibility.sequence DESC LIMIT 1
                    ))
            )
        )
        """
    }

    static func matchesCredential(postgres: Bool) -> SQLQueryString {
        let locksTeam: SQLQueryString = postgres ? "FOR SHARE OF team NOWAIT" : ""
        let locksAssigned: SQLQueryString = postgres ? "FOR SHARE OF assignment, owned, version NOWAIT" : ""
        let collation: SQLQueryString = postgres ? "COLLATE \"C\"" : "COLLATE BINARY"
        return """
            connection.credential_selection_audit_id IS NOT DISTINCT FROM NEW.credential_selection_audit_id AND (
                (connection.platform_assignment_id IS NULL AND EXISTS (
                    SELECT 1 FROM inference_credential_versions AS team
                    WHERE team.connection_id = connection.id AND team.id = NEW.credential_id AND team.state = 'active'
                    \(locksTeam)
                ))
                OR (connection.platform_assignment_id = NEW.platform_assignment_id
                    AND connection.platform_version_id = NEW.platform_version_id
                    AND \(matchingDefaultEligibility(collation: collation)) AND EXISTS (
                        SELECT 1 FROM integration_credential_assignments AS assignment
                        JOIN integration_credentials AS owned ON owned.id = assignment.credential_id
                        JOIN integration_credential_versions AS version ON version.credential_id = owned.id
                        WHERE assignment.id = NEW.platform_assignment_id AND assignment.group_id = connection.group_id
                            AND assignment.revocation_audit_id IS NULL AND owned.owner_group_id IS NULL AND owned.revocation_audit_id IS NULL
                            AND owned.adapter \(collation) = 'inference' AND owned.operation \(collation) = 'questionnaire-authoring'
                            AND owned.target \(collation) = registration.route_id
                            AND owned.target_revision \(collation) = CAST(registration.generation AS TEXT) || ':' || registration.evidence_sha256
                            AND version.id = NEW.platform_version_id AND version.state = 'active'
                        \(locksAssigned)
                    ))
            )
            """
    }

    private static func matchingIntent(postgres: Bool) -> SQLQueryString {
        func hex(_ value: SQLQueryString) -> SQLQueryString {
            postgres ? "encode(convert_to(\(value), 'UTF8'), 'hex')" : "lower(hex(\(value)))"
        }
        let locks: SQLQueryString = postgres ? "FOR SHARE OF connection NOWAIT" : ""
        let route = hex("NEW.route_id")
        let revision = hex("NEW.route_revision")
        let collation: SQLQueryString = postgres ? "COLLATE \"C\"" : "COLLATE BINARY"
        let credential: SQLQueryString = "lower(CAST(COALESCE(NEW.credential_id, NEW.platform_version_id) AS TEXT))"
        let selection = InferenceLedgerSchema.selectionAuditSuffix
        let dispatch: SQLQueryString = """
            \(credential) || '/' || \(route) || '/' || CAST(NEW.route_generation AS TEXT)
            || '/' || \(revision) || '/' || NEW.evidence_sha256 || '/' || NEW.upstream_allowance_id
            || '/' || CAST(NEW.reserved_input AS TEXT) || '/' || CAST(NEW.reserved_output AS TEXT) || '/' || NEW.settlement_digest
            || \(selection)
            """
        return """
            EXISTS (
                SELECT 1 FROM audit_events AS audit
                JOIN inference_connections AS connection ON connection.id = audit.target_id
                JOIN inference_route_registrations AS registration ON registration.route_id \(collation) = connection.route_id
                WHERE audit.id = NEW.audit_id AND audit.action = 'inference.connection.check.intent'
                    AND audit.outcome = 'succeeded' AND audit.scope_kind = 'group'
                    AND audit.group_id = connection.group_id AND audit.delegation_id IS NULL
                    AND audit.target_version \(collation) = \(credential) AND audit.inference_dispatch \(collation) = \(dispatch)
                    AND connection.route_id \(collation) = NEW.route_id AND connection.disabled_at IS NULL
                    AND (\(matchesCredential(postgres: postgres)))
                    AND registration.upstream_allowance_id = NEW.upstream_allowance_id
                    AND NOT registration.retired AND registration.generation = NEW.route_generation
                    AND registration.route_revision \(collation) = NEW.route_revision
                    AND registration.evidence_sha256 \(collation) = NEW.evidence_sha256
                    \(locks)
            )
            """
    }

    static func clock(on sql: any SQLDatabase) throws -> SQLQueryString {
        switch sql.dialect.name {
        case "postgresql": postgresClock
        case "sqlite": sqliteClock
        default: throw InferenceConnectionService.Failure.unavailable
        }
    }

    private static func postgresAllowanceLock(allowanceID: SQLQueryString) -> SQLQueryString {
        // A hash collision only serializes unrelated allowances. The fence compares the full ID.
        """
        pg_catalog.pg_advisory_xact_lock(
            pg_catalog.hashtextextended(('inference-connection-check:' || \(allowanceID)::text) COLLATE "C", 0)
        )
        """
    }

    static func lockAllowance(_ allowanceID: String, on sql: any SQLDatabase) async throws {
        switch sql.dialect.name {
        case "postgresql":
            let lock = postgresAllowanceLock(allowanceID: "\(bind: allowanceID)")
            try await sql.raw("SELECT \(lock)").run()
        case "sqlite":
            // The connection UPDATE has already taken the single writer lock.
            break
        default:
            throw InferenceConnectionService.Failure.unavailable
        }
    }

    static func hasCapacity(allowanceID: String, on sql: any SQLDatabase) async throws -> Bool {
        let now = try clock(on: sql)
        let fence = allowanceFence(allowanceID: "\(bind: allowanceID)", now: now)
        let row = try await sql.raw("SELECT NOT \(fence) AS available").first()
        return try row?.decode(column: "available", as: Bool.self) == true
    }

    /// Requires, on the database clock, that the attempt is open and still in its dispatch window.
    static func requireDispatch(_ auditID: UUID, on sql: any SQLDatabase) async throws {
        let now = try clock(on: sql)
        let row = try await sql.raw("""
            SELECT audit_id FROM inference_connection_check_attempts
            WHERE audit_id = \(bind: auditID) AND settled_at IS NULL AND reserved_at > \(now) - \(literal: checkDispatchWindowSeconds)
            """)
            .first()
        guard row != nil else { throw InferenceConnectionService.Failure.unavailable }
    }

    static func allowanceFence(allowanceID: SQLQueryString, now: SQLQueryString) -> SQLQueryString {
        // An open or uncertain check blocks by its reservation, any other by its settlement.
        """
        EXISTS (SELECT 1 FROM inference_connection_check_attempts
            WHERE upstream_allowance_id = \(allowanceID) AND (
                (result <> 'uncertain' AND settled_at >= \(now) - \(literal: minimumIntervalSeconds))
                OR ((settled_at IS NULL OR result = 'uncertain') AND reserved_at >= \(now) - \(literal: unknownOutcomeBlockSeconds))))
        """
    }

    private static func invalidInsert(now: SQLQueryString, postgres: Bool) -> SQLQueryString {
        let fence = allowanceFence(allowanceID: "NEW.upstream_allowance_id", now: now)
        return "NEW.settled_at IS NOT NULL OR NEW.reserved_at > \(now) OR NOT \(matchingIntent(postgres: postgres)) OR \(fence)"
    }

    private static func invalidUpdate(now: SQLQueryString) -> SQLQueryString {
        """
        OLD.settled_at IS NOT NULL OR NEW.settled_at IS NULL OR NEW.settled_at <> \(now)
        OR NEW.audit_id <> OLD.audit_id OR NEW.credential_id IS DISTINCT FROM OLD.credential_id
        OR NEW.platform_assignment_id IS DISTINCT FROM OLD.platform_assignment_id
        OR NEW.platform_version_id IS DISTINCT FROM OLD.platform_version_id
        OR NEW.credential_selection_audit_id IS DISTINCT FROM OLD.credential_selection_audit_id
        OR NEW.route_id <> OLD.route_id OR NEW.route_generation <> OLD.route_generation
        OR NEW.upstream_allowance_id <> OLD.upstream_allowance_id OR NEW.reserved_at <> OLD.reserved_at
        OR NEW.reserved_input <> OLD.reserved_input OR NEW.reserved_output <> OLD.reserved_output
        OR NEW.route_revision <> OLD.route_revision OR NEW.evidence_sha256 <> OLD.evidence_sha256
        """
    }
}


extension InferenceConnectionCheckSchema {
    static func prepare(on sql: any SQLDatabase, isPostgres: Bool) async throws { // swiftlint:disable:this function_body_length
        let usageType: SQLQueryString = isPostgres ? "" : """
            AND typeof(measured_input) IN ('null', 'integer') AND typeof(measured_output) IN ('null', 'integer')
            """
        let tableStorage: SQLQueryString = isPostgres ? "" : "WITHOUT ROWID"
        let allowanceCollation: SQLQueryString = isPostgres ? "COLLATE \"C\"" : "COLLATE BINARY"
        let generationType: SQLQueryString = isPostgres ? "BIGINT" : "BLOB"
        let generationCheck: SQLQueryString = isPostgres ? "" : "AND typeof(route_generation) = 'integer'"
        let digestCheck: SQLQueryString = isPostgres ? "evidence_sha256 !~ '[^0-9a-f]'" : """
            typeof(evidence_sha256) = 'text' AND instr(evidence_sha256, char(0)) = 0 AND evidence_sha256 NOT GLOB '*[^0-9a-f]*'
            """
        try await sql.raw("""
            CREATE TABLE inference_connection_check_attempts (
                audit_id UUID PRIMARY KEY REFERENCES audit_events(id) ON DELETE RESTRICT,
                credential_id UUID REFERENCES inference_credential_versions(id) ON DELETE RESTRICT,
                platform_assignment_id UUID REFERENCES integration_credential_assignments(id) ON DELETE RESTRICT,
                platform_version_id UUID REFERENCES integration_credential_versions(id) ON DELETE RESTRICT,
                credential_selection_audit_id UUID REFERENCES audit_events(id) ON DELETE RESTRICT,
                route_id TEXT NOT NULL CHECK (length(route_id) BETWEEN 1 AND 120),
                route_generation \(generationType) NOT NULL CHECK (route_generation > 0 \(generationCheck)),
                route_revision TEXT NOT NULL CHECK (length(route_revision) BETWEEN 1 AND 128),
                evidence_sha256 TEXT NOT NULL CHECK (length(evidence_sha256) = 64 AND \(digestCheck)),
                upstream_allowance_id TEXT \(allowanceCollation) NOT NULL,
                reserved_at BIGINT NOT NULL CHECK (reserved_at >= 0),
                reserved_input BIGINT NOT NULL CHECK (reserved_input = \(literal: InferenceConnectionCheck.inputTokenLimit)),
                reserved_output BIGINT NOT NULL CHECK (reserved_output = \(literal: InferenceConnectionCheck.outputTokenLimit)),
                settlement_digest TEXT NOT NULL CHECK (length(settlement_digest) = 64),
                measured_input BIGINT,
                measured_output BIGINT,
                settled_at BIGINT,
                result TEXT,
                CHECK (
                    (credential_id IS NOT NULL AND platform_assignment_id IS NULL AND platform_version_id IS NULL)
                    OR (credential_id IS NULL AND platform_assignment_id IS NOT NULL
                        AND platform_version_id IS NOT NULL AND credential_selection_audit_id IS NOT NULL)
                ),
                CHECK ((settled_at IS NULL AND result IS NULL AND measured_input IS NULL AND measured_output IS NULL)
                    OR (settled_at IS NOT NULL AND result IS NOT NULL \(usageType)
                        AND ((result = 'uncertain' AND COALESCE(measured_input, 0) >= 0 AND COALESCE(measured_output, 0) >= 0
                                AND ((measured_input IS NULL AND measured_output IS NULL)
                                    OR COALESCE(measured_input, 0) > reserved_input OR COALESCE(measured_output, 0) > reserved_output))
                            OR (measured_input IS NOT NULL AND measured_output IS NOT NULL AND (
                                (result = 'not_sent' AND measured_input = 0 AND measured_output = 0)
                                OR (result = 'passed' AND measured_input BETWEEN 1 AND reserved_input
                                    AND measured_output BETWEEN 1 AND reserved_output)
                                OR (result = 'failed' AND measured_input >= 0 AND measured_output >= 0))))))
            ) \(tableStorage)
            """)
            .run()
        try await sql.raw("""
            CREATE INDEX inference_check_allowance_settled ON inference_connection_check_attempts (upstream_allowance_id, settled_at)
            """)
            .run()
        for statement in isPostgres ? postgresGuards : sqliteGuards {
            try await sql.raw(statement).run()
        }
        if !isPostgres {
            try await installSQLiteInsertGuard(on: sql, eligibilityAvailable: false)
        }
    }

    static func revert(on sql: any SQLDatabase, isPostgres: Bool) async throws {
        // The enclosing migration has locked connections and refused rollback when any exist.
        try await sql.raw("DROP TABLE inference_connection_check_attempts").run()
        if isPostgres {
            try await sql.raw("DROP FUNCTION trove_guard_inference_connection_check()").run()
        }
    }
}
