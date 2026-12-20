// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit


enum InferenceRouteRegistrationSchema {
    private static let matchingRouteRegistration: SQLQueryString = """
        SELECT 1 FROM inference_connections AS connection
        JOIN inference_route_registrations AS registration ON registration.route_id = connection.route_id
        WHERE connection.id = NEW.connection_id AND connection.disabled_at IS NULL AND NOT registration.retired
            AND registration.generation = NEW.route_generation AND registration.route_revision = NEW.route_revision
            AND registration.evidence_sha256 = NEW.evidence_sha256
        """

    private static let overlappingApproval: SQLQueryString = """
        SELECT 1 FROM inference_connection_approvals AS previous
        WHERE previous.connection_id = NEW.connection_id AND previous.purpose = NEW.purpose
            AND previous.route_generation = NEW.route_generation
            AND previous.revoked_at IS NULL
            AND previous.valid_from < NEW.valid_until AND NEW.valid_from < previous.valid_until
        """
}


extension InferenceRouteRegistrationSchema {
    static let postgresRouteGuards: [SQLQueryString] = [
        """
        CREATE FUNCTION trove_guard_inference_route_registration() RETURNS trigger AS $$
        BEGIN
            IF TG_OP = 'INSERT' THEN
                IF NEW.generation IS DISTINCT FROM 1::bigint THEN
                    RAISE EXCEPTION 'Inference route registration must start at generation 1' USING ERRCODE = '23514';
                END IF;
            ELSIF NEW.id IS DISTINCT FROM OLD.id THEN
                RAISE EXCEPTION 'Inference route registration identity must be retained' USING ERRCODE = '23514';
            ELSIF NEW.route_id IS DISTINCT FROM OLD.route_id OR NEW.generation - 1 IS DISTINCT FROM OLD.generation THEN
                RAISE EXCEPTION 'Inference route registration must advance one generation' USING ERRCODE = '23514';
            END IF;
            IF TG_OP = 'UPDATE' AND NEW.upstream_allowance_id IS DISTINCT FROM OLD.upstream_allowance_id THEN
                RAISE EXCEPTION 'Inference route allowance must be retained' USING ERRCODE = '23514';
            END IF;
            PERFORM pg_catalog.pg_advisory_xact_lock(
                pg_catalog.hashtext('trove-inference-route-registration'), pg_catalog.hashtext(NEW.route_id COLLATE "C")
            );
            RETURN NEW;
        END;
        $$ LANGUAGE plpgsql
        """,
        """
        CREATE FUNCTION trove_require_inference_approval_registration() RETURNS trigger AS $$
        DECLARE
            route TEXT;
        BEGIN
            IF pg_catalog.current_setting('transaction_isolation') <> 'read committed' THEN
                RAISE EXCEPTION 'Inference approval requires read committed isolation' USING ERRCODE = '23514';
            END IF;
            -- Serialize overlapping approval inserts on the same connection using the service's lock order.
            SELECT route_id INTO route FROM inference_connections WHERE id = NEW.connection_id FOR NO KEY UPDATE;
            PERFORM pg_catalog.pg_advisory_xact_lock_shared(
                pg_catalog.hashtext('trove-inference-route-registration'), pg_catalog.hashtext(route COLLATE "C")
            );
            IF NOT EXISTS (\(matchingRouteRegistration)) THEN
                RAISE EXCEPTION 'Inference approval requires the active route registration' USING ERRCODE = '23514';
            END IF;
            IF EXISTS (\(overlappingApproval)) THEN
                RAISE EXCEPTION 'Inference approvals cannot overlap' USING ERRCODE = '23514';
            END IF;
            RETURN NEW;
        END;
        $$ LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp
        """,
        """
        CREATE TRIGGER inference_route_registration_advance BEFORE INSERT OR UPDATE ON inference_route_registrations
        FOR EACH ROW EXECUTE FUNCTION trove_guard_inference_route_registration()
        """,
        """
        CREATE TRIGGER inference_route_registration_preserve BEFORE DELETE OR TRUNCATE ON inference_route_registrations
        FOR EACH STATEMENT EXECUTE FUNCTION trove_preserve_inference_history()
        """,
        """
        CREATE TRIGGER inference_approval_registration BEFORE INSERT ON inference_connection_approvals
        FOR EACH ROW EXECUTE FUNCTION trove_require_inference_approval_registration()
        """,
        "REVOKE ALL ON TABLE inference_route_registrations FROM PUBLIC",
        "REVOKE ALL ON FUNCTION trove_guard_inference_route_registration() FROM PUBLIC",
        "REVOKE ALL ON FUNCTION trove_require_inference_approval_registration() FROM PUBLIC"
    ]
}


extension InferenceRouteRegistrationSchema {
    static let sqliteApprovalGuard: SQLQueryString = """
        CREATE TRIGGER inference_approval_registration BEFORE INSERT ON inference_connection_approvals
        WHEN NOT EXISTS (\(matchingRouteRegistration))
            OR EXISTS (\(overlappingApproval))
        BEGIN SELECT RAISE(ABORT, 'Inference approval requires a single active route approval'); END
        """

    static let sqliteRouteGuards: [SQLQueryString] = [
        """
        CREATE TRIGGER inference_route_registration_initial BEFORE INSERT ON inference_route_registrations
        WHEN NEW.generation IS NOT 1
            OR EXISTS (SELECT 1 FROM inference_route_registrations WHERE route_id = NEW.route_id OR id = NEW.id)
        BEGIN SELECT RAISE(ABORT, 'Inference route registration must start at generation 1 and be retained'); END
        """,
        """
        CREATE TRIGGER inference_route_registration_advance BEFORE UPDATE ON inference_route_registrations
        WHEN NEW.id COLLATE BINARY IS NOT OLD.id OR NEW.route_id IS NOT OLD.route_id
            OR NEW.generation - 1 IS NOT OLD.generation OR NEW.upstream_allowance_id IS NOT OLD.upstream_allowance_id
        BEGIN SELECT RAISE(ABORT, 'Inference route registration must advance one generation and retain its identity and allowance'); END
        """,
        """
        CREATE TRIGGER inference_route_registration_preserve BEFORE DELETE ON inference_route_registrations
        BEGIN SELECT RAISE(ABORT, 'Inference route registration must be retained'); END
        """,
        sqliteApprovalGuard
    ]
}


extension InferenceRouteRegistrationSchema {
    static func registrationTable(forPostgres: Bool, tableStorage: SQLQueryString) -> SQLQueryString {
        let registrationIDType: SQLQueryString = forPostgres ? "UUID" : "UUID COLLATE NOCASE"
        let registrationIDCheck: SQLQueryString = forPostgres ? "" : """
            CHECK (typeof(id) = 'text' AND instr(id, char(0)) = 0 AND id GLOB \(literal: CreateInferenceConnections.sqliteUUIDPattern))
            """
        let generationType: SQLQueryString = forPostgres ? "BIGINT" : "BLOB"
        let generationCheck: SQLQueryString = forPostgres ? "" : "AND typeof(generation) = 'integer'"
        let registrationDigestCheck: SQLQueryString = forPostgres ? """
            AND evidence_sha256 COLLATE "C" ~ '^[0-9a-f]{64}$'
            """ : """
            AND typeof(evidence_sha256) = 'text' AND instr(evidence_sha256, char(0)) = 0
            AND evidence_sha256 NOT GLOB '*[^0-9a-f]*'
            """
        let registrationTextCheck: SQLQueryString = forPostgres ? "" : """
            , CHECK (typeof(route_id) = 'text' AND instr(route_id, char(0)) = 0)
            , CHECK (typeof(route_revision) = 'text' AND instr(route_revision, char(0)) = 0)
            """
        let allowanceCollation: SQLQueryString = forPostgres ? "COLLATE \"C\"" : "COLLATE BINARY"
        let allowanceCheck: SQLQueryString = forPostgres ? "upstream_allowance_id !~ '[^a-z0-9_-]'" : """
            typeof(upstream_allowance_id) = 'text' AND instr(upstream_allowance_id, char(0)) = 0
            AND upstream_allowance_id NOT GLOB '*[^a-z0-9_-]*'
            """
        let registrationStateCheck: SQLQueryString = forPostgres ? "" : """
            CHECK (typeof(retired) = 'integer' AND retired IN (0, 1))
            """
        return """
        CREATE TABLE inference_route_registrations (
            id \(registrationIDType) NOT NULL UNIQUE \(registrationIDCheck),
            route_id TEXT PRIMARY KEY NOT NULL CHECK (length(route_id) BETWEEN 1 AND 120),
            generation \(generationType) NOT NULL CHECK (generation > 0 \(generationCheck)),
            route_revision TEXT NOT NULL CHECK (length(route_revision) BETWEEN 1 AND 128),
            evidence_sha256 TEXT NOT NULL CHECK (length(evidence_sha256) = 64 \(registrationDigestCheck)),
            upstream_allowance_id TEXT \(allowanceCollation) NOT NULL
                CHECK (length(upstream_allowance_id) BETWEEN 1 AND 120 AND \(allowanceCheck)),
            retired BOOLEAN NOT NULL DEFAULT FALSE \(registrationStateCheck)
            \(registrationTextCheck)
        ) \(tableStorage)
        """
    }
}
