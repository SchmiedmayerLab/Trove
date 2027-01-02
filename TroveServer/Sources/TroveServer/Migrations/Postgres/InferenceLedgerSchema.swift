// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit


enum InferenceLedgerSchema {
    static let hostedCapacityConstraint = "hosted_authoring_allowance_capacity"
    static let hostedCapacityMessage = "Hosted authoring allowance exhausted"
    static let checkCapacityConstraint = "inference_connection_check_allowance_capacity"
    static let checkCapacityMessage = "Inference check allowance exhausted"

    /// Seconds after its reservation in which an authoring request may be sent. No route may have a longer timeout.
    static let authoringDispatchWindowSeconds = 120
    /// Seconds in which a provider may still finish a request after the connection ended.
    ///
    /// This is an assumption: the provider does not confirm when it stops. It covers the longest configured answer at a
    /// slow generation rate.
    private static let providerCompletionSeconds = 3480
    /// A request without a known outcome can use tokens only this long after its reservation.
    static let unknownOutcomeCarrySeconds = authoringDispatchWindowSeconds + providerCompletionSeconds

    /// A settlement presents the preimage of the stored digest.
    ///
    /// After a restore no process holds the preimage. The schema owner may then settle without usage, which the
    /// tables admit only as uncertain. An uncertain reservation is charged like an open one, by the time of its reservation.
    private static let lacksSettlementProof: SQLQueryString = """
        encode(sha256(convert_to(NEW.settlement_digest, 'UTF8')), 'hex') IS DISTINCT FROM OLD.settlement_digest
            AND NOT (NEW.settlement_digest = OLD.settlement_digest AND NEW.measured_input IS NULL AND NEW.measured_output IS NULL
                AND current_user = (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = TG_RELID))
        """

    static var selectionAuditSuffix: SQLQueryString {
        """
        COALESCE('/' || lower(CAST(NEW.credential_selection_audit_id AS TEXT)), '')
        || COALESCE('/assigned/' || lower(CAST(NEW.platform_assignment_id AS TEXT)), '')
        """
    }

    /// The condition that selects the attempts charged on a day.
    ///
    /// A known outcome counts on the days of its reservation and its settlement. An open or uncertain attempt has no known
    /// end, so it counts on every day that its reservation and the carry reach. Its settlement time does not matter.
    private static func isCharged(on day: SQLQueryString, outcome: SQLQueryString) -> SQLQueryString {
        """
        (reserved_at >= \(day) OR (\(outcome) <> 'uncertain' AND settled_at >= \(day))
            OR ((settled_at IS NULL OR \(outcome) = 'uncertain') AND reserved_at >= \(day) - \(literal: unknownOutcomeCarrySeconds)))
        """
    }

    /// Charges an attempt without a known outcome in full, and a check at least its fixed budget unless positively unsent.
    static func hasCapacity(
        allowance: SQLQueryString, day: SQLQueryString, input: SQLQueryString, output: SQLQueryString
    ) -> SQLQueryString {
        """
        EXISTS (
            SELECT 1 FROM hosted_authoring_allowance_limits p
            CROSS JOIN (
                SELECT COALESCE(SUM(i), 0) AS used_input, COALESCE(SUM(o), 0) AS used_output FROM (
                    SELECT CASE WHEN outcome = 'uncertain' AND COALESCE(measured_input, 0) < reserved_input
                            THEN reserved_input ELSE COALESCE(measured_input, reserved_input) END AS i,
                        CASE WHEN outcome = 'uncertain' AND COALESCE(measured_output, 0) < reserved_output
                            THEN reserved_output ELSE COALESCE(measured_output, reserved_output) END AS o
                    FROM hosted_authoring_attempts WHERE allowance_id = \(allowance)
                        AND \(isCharged(on: day, outcome: "outcome"))
                    UNION ALL
                    SELECT CASE WHEN measured_input > reserved_input THEN measured_input ELSE reserved_input END,
                        CASE WHEN measured_output > reserved_output THEN measured_output ELSE reserved_output END
                    FROM inference_connection_check_attempts WHERE upstream_allowance_id = \(allowance)
                        AND (result IS NULL OR result <> 'not_sent')
                        AND \(isCharged(on: day, outcome: "result"))
                ) charges
            ) usage WHERE p.id = \(allowance) AND usage.used_input <= p.daily_input - \(input)
                AND usage.used_output <= p.daily_output - \(output)
        )
        """
    }

    // Initial team-owned connections use the original audit format.
    static func selectionAuditSuffix(_ epoch: UUID?, assignmentID: UUID?) -> String {
        (epoch.map { "/" + $0.uuidString.lowercased() } ?? "") + (assignmentID.map { "/assigned/" + $0.uuidString.lowercased() } ?? "")
    }

    /// SQL counterpart to HostedAuthoringUsage.disclosureBinding.
    static func disclosureBinding(attempt: SQLIdentifier, revision: SQLQueryString) -> SQLQueryString {
        let fields: SQLQueryString = """
            lower(CAST(\(revision) AS TEXT)) || '/' || lower(CAST(\(attempt).request_id AS TEXT)) || '/'
            || lower(CAST(\(attempt).component_id AS TEXT)) || '/' || \(attempt).source_digest || '/' || \(attempt).passages_digest
            || '/' || \(attempt).questionnaire_digest || '/' || COALESCE(\(attempt).previous_review_digest, '') || '/'
            || lower(CAST(\(attempt).approval_id AS TEXT)) || '/' || lower(CAST(COALESCE(\(attempt).credential_id, \(attempt).platform_version_id) AS TEXT)) || '/'
            || CAST(\(attempt).reserved_input AS TEXT) || '/' || CAST(\(attempt).reserved_output AS TEXT) || '/' || \(attempt).settlement_digest
            """
        return fields
    }

    static func principalScopeAllows(
        scope: SQLQueryString, issuer: SQLQueryString, subject: SQLQueryString, postgres: Bool
    ) -> SQLQueryString {
        postgres ? """
            \(scope)::jsonb @> jsonb_build_array(jsonb_build_object('issuer', \(issuer), 'subject', \(subject)))
            AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(\(scope)::jsonb) entry
                WHERE jsonb_typeof(entry -> 'issuer') IS DISTINCT FROM 'string'
                    OR jsonb_typeof(entry -> 'subject') IS DISTINCT FROM 'string')
            """ : """
            json_type(\(scope)) = 'array'
            AND NOT EXISTS (SELECT 1 FROM json_each(\(scope)) entry
                WHERE CASE WHEN entry.type = 'object' THEN
                    json_type(entry.value, '$.issuer') IS NOT 'text' OR json_type(entry.value, '$.subject') IS NOT 'text'
                    ELSE TRUE END)
            AND EXISTS (SELECT 1 FROM json_each(\(scope)) principal
                WHERE CASE WHEN principal.type = 'object' THEN
                    principal.value ->> 'issuer' = \(issuer) AND principal.value ->> 'subject' = \(subject)
                    ELSE FALSE END)
            """
    }

    private static func hostedInputsMatch(postgres: Bool) -> SQLQueryString {
        // Codable stores the questionnaire string in the enum case's unlabeled payload.
        if postgres {
            return """
                pg_catalog.encode(pg_catalog.sha256(j.source_bytes), 'hex') = NEW.source_digest
                AND pg_catalog.encode(pg_catalog.sha256(j.passages), 'hex') = NEW.passages_digest
                AND jsonb_typeof(part.data::jsonb #> '{questionnaire,_0,questionnaire}') = 'string'
                AND pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
                    part.data::jsonb #>> '{questionnaire,_0,questionnaire}', 'UTF8')), 'hex') = NEW.questionnaire_digest
                AND pg_catalog.encode(pg_catalog.sha256(j.candidate), 'hex') IS NOT DISTINCT FROM NEW.previous_review_digest
                """
        }
        // SQLite checks presence here. The service verifies the digests in its claim transaction.
        return """
            j.source_bytes IS NOT NULL
            AND j.passages IS NOT NULL
            AND json_type(CAST(part.data AS TEXT), '$.questionnaire._0.questionnaire') = 'text'
            AND (j.candidate IS NULL) = (NEW.previous_review_digest IS NULL)
            """
    }

    private static func hostedIntent(postgres: Bool) -> SQLQueryString {
        let now: SQLQueryString = postgres ? "clock_timestamp()" : "(julianday('now') - 2440587.5) * 86400.0"
        let principal = principalScopeAllows(scope: "p.principal_scope", issuer: "a.actor_issuer", subject: "a.actor_subject", postgres: postgres)
        let locks: SQLQueryString = postgres ? "FOR SHARE OF s, j, part, p, connection NOWAIT" : ""
        let fields = disclosureBinding(attempt: SQLIdentifier("new"), revision: "j.base_revision")
        let dispatch: SQLQueryString = "(\(fields) || \(selectionAuditSuffix))"
        return """
        EXISTS (
            SELECT 1 FROM audit_events a
            JOIN authoring_jobs j ON j.id = a.target_id AND j.study_id = a.study_id
            JOIN studies s ON s.id = j.study_id AND s.group_id = a.group_id
            JOIN components part ON part.id = NEW.component_id AND part.study_id = s.id AND part.type = 'questionnaire'
            JOIN inference_connection_approvals p ON p.id = NEW.approval_id
            JOIN inference_connections connection ON connection.id = p.connection_id AND connection.group_id = a.group_id
            JOIN inference_route_registrations registration ON registration.route_id = connection.route_id AND NOT registration.retired
            JOIN hosted_authoring_allowance_limits allowance ON allowance.id = registration.upstream_allowance_id
            CROSS JOIN (SELECT \(now) AS value) AS validation_clock
            WHERE a.id = NEW.audit_id AND a.action = 'authoring.job.disclosure' AND a.outcome = 'disclosure_intent'
                AND a.scope_kind = 'study' AND a.delegation_id IS NULL AND j.id = NEW.job_id
                AND lower(a.target_version) = lower(CAST(j.base_revision AS TEXT)) AND a.inference_dispatch = \(dispatch) AND j.base_revision = s.draft_revision
                AND EXISTS (SELECT 1 FROM audit_events creator WHERE creator.target_id = j.id
                    AND creator.action = 'authoring.job.created' AND creator.outcome = 'succeeded'
                    AND creator.study_id = j.study_id AND creator.actor_issuer = a.actor_issuer
                    AND creator.actor_subject = a.actor_subject AND creator.delegation_id IS NULL
                    AND creator.executing_client_id IS NOT DISTINCT FROM a.executing_client_id)
                AND j.source_digest = NEW.source_digest AND j.status = 'extracted' AND j.applied_revision IS NULL
                AND \(hostedInputsMatch(postgres: postgres))
                AND j.work_until > validation_clock.value AND (j.lease_until IS NULL OR j.lease_until <= validation_clock.value)
                AND connection.disabled_at IS NULL AND p.revoked_at IS NULL
                AND (\(InferenceConnectionCheckSchema.matchesCredential(postgres: postgres)))
                AND p.valid_from <= validation_clock.value AND p.valid_until > validation_clock.value AND \(principal)
                AND registration.route_id = NEW.route_id AND registration.generation = NEW.route_generation
                AND registration.upstream_allowance_id = NEW.allowance_id
                AND p.purpose = 'questionnaire-authoring' AND p.route_generation = registration.generation
                AND p.route_revision = registration.route_revision AND p.evidence_sha256 = registration.evidence_sha256
                AND NOT EXISTS (SELECT 1 FROM inference_connection_approvals other
                    WHERE other.id <> p.id AND other.connection_id = connection.id AND other.purpose = p.purpose
                        AND other.route_generation = registration.generation AND other.route_revision = registration.route_revision
                        AND other.evidence_sha256 = registration.evidence_sha256 AND other.revoked_at IS NULL
                        AND other.valid_from <= validation_clock.value AND other.valid_until > validation_clock.value)
                \(locks)
        )
        """
    }

    static func install(on sql: any SQLDatabase, postgres: Bool) async throws {
        if postgres {
            try await installPostgres(on: sql)
        } else {
            try await installSQLite(on: sql)
        }
    }

    private static func installPostgres(on sql: any SQLDatabase) async throws {
        let capacity = hasCapacity(allowance: "pool", day: "day_start", input: "NEW.reserved_input", output: "NEW.reserved_output")
        try await sql.raw("""
            CREATE FUNCTION trove_guard_inference_ledger() RETURNS trigger LANGUAGE plpgsql
            SET search_path = pg_catalog, public, pg_temp AS $$
            DECLARE pool text; instant bigint; day_start bigint;
            BEGIN
                IF current_setting('transaction_isolation') <> 'read committed' THEN
                    RAISE EXCEPTION 'Inference accounting requires read committed isolation';
                END IF;
                IF TG_TABLE_NAME = 'hosted_authoring_attempts' THEN pool := NEW.allowance_id;
                ELSE pool := NEW.upstream_allowance_id; END IF;
                IF TG_OP = 'INSERT' THEN
                    PERFORM pg_advisory_xact_lock_shared(hashtext('trove-inference-route-registration'), hashtext(NEW.route_id COLLATE "C"));
                END IF;
                PERFORM pg_advisory_xact_lock(hashtextextended('trove-hosted-authoring-budget:' || pool, 0));
                IF TG_OP = 'INSERT' AND TG_TABLE_NAME = 'hosted_authoring_attempts' THEN
                    IF NOT \(hostedIntent(postgres: true)) THEN
                        RAISE EXCEPTION 'Invalid hosted disclosure intent' USING ERRCODE = '23514';
                    END IF;
                END IF;
                instant := floor(extract(epoch FROM clock_timestamp()))::bigint;
                IF TG_OP = 'UPDATE' THEN
                    IF \(lacksSettlementProof) THEN
                        RAISE EXCEPTION 'Invalid settlement proof' USING ERRCODE = '23514';
                    END IF;
                    NEW.settlement_digest := OLD.settlement_digest;
                    NEW.settled_at := instant;
                ELSE
                    NEW.reserved_at := instant;
                    day_start := instant - instant % 86400;
                    IF NOT \(capacity) THEN
                        IF TG_TABLE_NAME = 'hosted_authoring_attempts' THEN
                            RAISE EXCEPTION \(literal: hostedCapacityMessage)
                                USING ERRCODE = '23514', CONSTRAINT = \(literal: hostedCapacityConstraint);
                        END IF;
                        RAISE EXCEPTION \(literal: checkCapacityMessage) USING ERRCODE = '23514', CONSTRAINT = \(literal: checkCapacityConstraint);
                    END IF;
                END IF;
                RETURN NEW;
            END; $$
            """)
            .run()
        // Run after the transition guards. They validate the caller's update before we stamp the database time.
        for table in ["hosted_authoring_attempts", "inference_connection_check_attempts"] {
            try await sql.raw("""
                CREATE TRIGGER z_ledger_write BEFORE INSERT OR UPDATE ON \(ident: table)
                FOR EACH ROW EXECUTE FUNCTION trove_guard_inference_ledger()
                """)
                .run()
        }
        try await sql.raw("REVOKE ALL ON FUNCTION trove_guard_inference_ledger() FROM PUBLIC").run()
    }

    private static func installSQLite(on sql: any SQLDatabase) async throws {
        for (table, column) in [("hosted_authoring_attempts", "allowance_id"), ("inference_connection_check_attempts", "upstream_allowance_id")] {
            let hosted = table == "hosted_authoring_attempts"
            let day: SQLQueryString = "(NEW.reserved_at - NEW.reserved_at % 86400)"
            let capacity = hasCapacity(allowance: "NEW.\(ident: column)", day: day, input: "NEW.reserved_input", output: "NEW.reserved_output")
            let admission: SQLQueryString = hosted ? """
                BEGIN
                    SELECT CASE
                        WHEN NEW.reserved_at IS NOT unixepoch('now') OR NOT \(hostedIntent(postgres: false))
                            THEN RAISE(ABORT, 'Invalid inference admission')
                        WHEN NOT \(capacity) THEN RAISE(ABORT, \(literal: hostedCapacityMessage))
                    END;
                END
                """ : """
                BEGIN
                    SELECT CASE
                        WHEN NEW.reserved_at IS NOT unixepoch('now') THEN RAISE(ABORT, 'Invalid inference admission')
                        WHEN NOT \(capacity) THEN RAISE(ABORT, \(literal: checkCapacityMessage))
                    END;
                END
                """
            try await sql.raw("""
                CREATE TRIGGER \(ident: table + "_admission") BEFORE INSERT ON \(ident: table)
                \(admission)
                """)
                .run()
            try await sql.raw("""
                CREATE TRIGGER \(ident: table + "_settlement") BEFORE UPDATE ON \(ident: table)
                WHEN NEW.settlement_digest IS NOT OLD.settlement_digest OR NEW.settled_at IS NOT unixepoch('now')
                    OR trove_owns_settlement(OLD.settlement_digest) IS NOT 1
                BEGIN SELECT RAISE(ABORT, 'Invalid inference settlement'); END
                """)
                .run()
        }
    }

    static func revert(on sql: any SQLDatabase, postgres: Bool) async throws {
        if postgres {
            for table in ["hosted_authoring_attempts", "inference_connection_check_attempts"] {
                try await sql.raw("DROP TRIGGER z_ledger_write ON \(ident: table)").run()
            }
            try await sql.raw("DROP FUNCTION trove_guard_inference_ledger()").run()
        } else {
            try await sql.raw("DROP TRIGGER inference_connection_check_attempts_admission").run()
            try await sql.raw("DROP TRIGGER inference_connection_check_attempts_settlement").run()
        }
    }
}
