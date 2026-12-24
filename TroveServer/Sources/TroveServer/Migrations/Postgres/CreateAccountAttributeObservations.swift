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
import Vapor


/// The single-row retention policy belongs to the schema owner. The serving role reads it and deletes only through the
/// expiry view, so serving credentials cannot change retention or remove unexpired observations.
struct CreateAccountAttributeObservations: AsyncMigration {
    enum RollbackError: Error { case retainedEvidence }

    /// `ACCOUNT_ATTRIBUTE_RETENTION_SECONDS` at schema initialization. Absent keeps observations for the account lifetime.
    var retentionSetting: String? = Environment.get("ACCOUNT_ATTRIBUTE_RETENTION_SECONDS")

    private static func createDisclosureLinks(on transaction: any Database, sql: any SQLDatabase) async throws {
        // A receipt outlives the observation value. Its consent row retains the accepted revision.
        try await transaction.schema("account_attribute_disclosures")
            .field("receipt_id", .uuid, .identifier(auto: false), .required)
            .field("participant_id", .uuid, .required, .references("participants", "id", onDelete: .restrict))
            .field("observation_id", .uuid, .required)
            .field("enrollment_id", .uuid, .required)
            .field("study_id", .uuid, .required)
            .foreignKey(
                ["enrollment_id", "study_id", "participant_id"],
                references: "enrollments",
                ["id", "study_id", "participant_id"],
                onDelete: .restrict,
                name: "attribute_disclosure_enrollment_fk"
            )
            .field("consent_id", .uuid, .required, .references("enrollment_consents", "id", onDelete: .restrict))
            .createWithoutSQLiteRowID(on: sql)
        try await sql.raw("""
            CREATE INDEX account_attribute_disclosure_observation ON account_attribute_disclosures (participant_id, observation_id)
            """)
            .run()
        try await protectDisclosureProvenance(postgres: transaction is any PostgresDatabase, on: sql)
    }

    private static func protectDisclosureProvenance(postgres: Bool, on sql: any SQLDatabase) async throws {
        // The observation row is fenced against expiry until the receipt commits.
        let schema: SQLQueryString = postgres ? "public." : ""
        let fence: SQLQueryString = postgres ? " FOR KEY SHARE OF o" : ""
        let evidenceMatches: SQLQueryString = """
            EXISTS (SELECT 1 FROM \(schema)account_attribute_observations o
                JOIN \(schema)enrollments e ON e.id = NEW.enrollment_id AND e.participant_id = o.participant_id
                JOIN \(schema)enrollment_consents c ON c.enrollment_id = e.id AND c.revision = e.current_revision
                JOIN \(schema)studies s ON s.id = e.study_id AND s.id = NEW.study_id
                JOIN \(schema)audit_events a ON a.account_attribute_receipt_id = NEW.receipt_id
                    AND a.study_id = s.id AND a.group_id = s.group_id AND a.outcome = 'disclosure_intent'
                WHERE o.participant_id = NEW.participant_id AND o.observation_id = NEW.observation_id AND c.id = NEW.consent_id\(fence))
            """
        if postgres {
            try await sql.raw("""
                CREATE FUNCTION public.trove_check_account_attribute_disclosure() RETURNS trigger
                LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
                BEGIN
                    -- Advance the owner's row version so older snapshots cannot admit a reserved ID.
                    UPDATE public.participants SET id = id WHERE id = NEW.participant_id;
                    IF NOT \(evidenceMatches) THEN
                        RAISE EXCEPTION 'Disclosure requires matching observation, consent and audit' USING ERRCODE = '23503';
                    END IF;
                    RETURN NEW;
                END;
                $$
                """)
                .run()
            try await sql.raw("""
                CREATE TRIGGER account_attribute_disclosures_check_observation BEFORE INSERT ON account_attribute_disclosures
                FOR EACH ROW EXECUTE FUNCTION public.trove_check_account_attribute_disclosure()
                """)
                .run()
            try await sql.raw("REVOKE ALL ON FUNCTION public.trove_check_account_attribute_disclosure() FROM PUBLIC").run()
        } else {
            try await sql.raw("""
                CREATE TRIGGER account_attribute_disclosures_check_observation BEFORE INSERT ON account_attribute_disclosures
                WHEN NOT \(evidenceMatches)
                BEGIN SELECT RAISE(ABORT, 'Disclosure requires matching observation, consent and audit'); END
                """)
                .run()
        }
    }

    /// A retained receipt reserves its identity even after the schema owner expires the value.
    private static func reserveDisclosedIdentities(postgres: Bool, on sql: any SQLDatabase) async throws {
        let schema: SQLQueryString = postgres ? "public." : ""
        let reserved: SQLQueryString = """
            EXISTS (SELECT 1 FROM \(schema)account_attribute_disclosures
                WHERE participant_id = NEW.participant_id AND observation_id = NEW.observation_id)
            """
        if postgres {
            // Only the trigger reads the insert-only receipt table. Check after unique-key arbitration.
            try await sql.raw("""
                CREATE FUNCTION public.trove_guard_disclosed_observation_id() RETURNS trigger
                LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
                BEGIN
                    -- A concurrent receipt must be visible, or this writer must retry its transaction.
                    PERFORM 1 FROM public.participants WHERE id = NEW.participant_id FOR SHARE;
                    IF NOT FOUND THEN
                        RAISE EXCEPTION 'Observation owner is unavailable' USING ERRCODE = '23503';
                    END IF;
                    IF \(reserved) THEN
                        RAISE EXCEPTION 'Disclosed observation identity is reserved' USING ERRCODE = '23505';
                    END IF;
                    RETURN NEW;
                END;
                $$
                """)
                .run()
            try await sql.raw("""
                CREATE TRIGGER account_attribute_observations_reserved_id AFTER INSERT ON account_attribute_observations
                FOR EACH ROW EXECUTE FUNCTION public.trove_guard_disclosed_observation_id()
                """)
                .run()
            try await sql.raw("REVOKE ALL ON FUNCTION public.trove_guard_disclosed_observation_id() FROM PUBLIC").run()
        } else {
            try await sql.raw("""
                CREATE TRIGGER account_attribute_observations_reserved_id AFTER INSERT ON account_attribute_observations
                WHEN \(reserved)
                BEGIN SELECT RAISE(ABORT, 'Disclosed observation identity is reserved'); END
                """)
                .run()
        }
    }

    private static func createPolicy(retention: Int64?, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE TABLE account_attribute_policy (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                retention_us BIGINT CHECK (retention_us IS NULL OR retention_us > 0)
            )
            """)
            .run()
        try await sql.raw("""
            INSERT INTO account_attribute_policy (id, retention_us) VALUES (1, \(bind: retention.map { $0 * 1_000_000 }))
            """)
            .run()
    }

    private static func createExpiryView(postgres: Bool, on sql: any SQLDatabase) async throws {
        // SQLite exposes its clock to millisecond precision.
        let clock: SQLQueryString = postgres
            ? "EXTRACT(EPOCH FROM CURRENT_TIMESTAMP) * 1000000"
            : "strftime('%s', 'now') * 1000000 + CAST(substr(strftime('%f', 'now'), 4) AS INTEGER) * 1000"
        try await sql.raw("""
            CREATE VIEW expired_account_attribute_observations AS
            SELECT participant_id, observation_id FROM account_attribute_observations
            WHERE observed_us <= \(clock) - (SELECT retention_us FROM account_attribute_policy WHERE id = 1)
            """)
            .run()
    }

    private static func protectSQLiteRows(on sql: any SQLDatabase) async throws {
        // REPLACE can skip DELETE triggers when recursive triggers are disabled.
        let identities: [(String, SQLQueryString)] = [
            ("account_attribute_observations", "participant_id = NEW.participant_id AND observation_id = NEW.observation_id"),
            ("account_attribute_disclosures", "receipt_id = NEW.receipt_id")
        ]
        for (table, identity) in identities {
            try await sql.raw("""
                CREATE TRIGGER \(ident: table + "_no_replace") BEFORE INSERT ON \(ident: table)
                WHEN EXISTS (SELECT 1 FROM \(ident: table) WHERE \(identity))
                BEGIN SELECT RAISE(ABORT, 'Account attribute evidence is append-only'); END
                """)
                .run()
            try await sql.raw("""
                CREATE TRIGGER \(ident: table + "_no_update") BEFORE UPDATE ON \(ident: table)
                BEGIN SELECT RAISE(ABORT, 'Account attribute evidence is append-only'); END
                """)
                .run()
        }
        try await sql.raw("""
            CREATE TRIGGER account_attribute_disclosures_no_delete BEFORE DELETE ON account_attribute_disclosures
            BEGIN SELECT RAISE(ABORT, 'Account attribute evidence is append-only'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER account_attribute_observations_no_delete BEFORE DELETE ON account_attribute_observations
            WHEN NOT EXISTS (SELECT 1 FROM expired_account_attribute_observations
                WHERE participant_id = OLD.participant_id AND observation_id = OLD.observation_id)
            BEGIN SELECT RAISE(ABORT, 'Account attribute observation is retained'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER expired_account_attribute_observations_delete INSTEAD OF DELETE ON expired_account_attribute_observations
            BEGIN
                DELETE FROM account_attribute_observations
                WHERE participant_id = OLD.participant_id AND observation_id = OLD.observation_id;
            END
            """)
            .run()
    }

    func prepare(on database: any Database) async throws {
        let retention = try AccountAttributeSettings.retentionSeconds(retentionSetting)
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let postgres = transaction is any PostgresDatabase
            try await Self.createPolicy(retention: retention, on: sql)
            // Revocation retains source and installation identities for provenance.
            try await transaction.schema("account_attribute_observations")
                .field("participant_id", .uuid, .required, .references("participants", "id", onDelete: .cascade))
                .field("source_id", .uuid, .required)
                .field("registration_id", .uuid, .required)
                .field("observation_id", .uuid, .required)
                .field("attribute", .string, .required)
                .field("value", .string, .required)
                .field("observed_us", .int64, .required)
                .compositeIdentifier(over: "participant_id", "observation_id")
                .foreignKey(
                    ["participant_id", "source_id", "registration_id"],
                    references: "source_installations",
                    ["participant_id", "source_id", "registration_id"],
                    onDelete: .restrict
                )
                .createWithoutSQLiteRowID(on: sql)
            try await sql.raw("""
                CREATE INDEX account_attribute_order ON account_attribute_observations
                (participant_id, attribute, observed_us, registration_id, observation_id)
                """)
                .run()
            try await Self.createDisclosureLinks(on: transaction, sql: sql)
            try await Self.reserveDisclosedIdentities(postgres: postgres, on: sql)
            try await Self.createExpiryView(postgres: postgres, on: sql)
            if !postgres {
                try await Self.protectSQLiteRows(on: sql)
            }
            try await sql.raw("CREATE INDEX account_attribute_expiration ON account_attribute_observations (observed_us)").run()
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let postgres = transaction is any PostgresDatabase
            if postgres {
                try await sql.raw("""
                    LOCK TABLE account_attribute_observations, account_attribute_disclosures IN ACCESS EXCLUSIVE MODE
                    """)
                    .run()
            }
            let retained = try await sql.raw("""
                SELECT 1 FROM account_attribute_observations UNION ALL SELECT 1 FROM account_attribute_disclosures LIMIT 1
                """)
                .first()
            guard retained == nil else { throw RollbackError.retainedEvidence }
            try await sql.raw("DROP VIEW expired_account_attribute_observations").run()
            try await transaction.schema("account_attribute_disclosures").delete()
            try await transaction.schema("account_attribute_observations").delete()
            try await sql.raw("DROP TABLE account_attribute_policy").run()
            if postgres {
                try await sql.raw("DROP FUNCTION public.trove_check_account_attribute_disclosure()").run()
                try await sql.raw("DROP FUNCTION public.trove_guard_disclosed_observation_id()").run()
            }
        }
    }
}
