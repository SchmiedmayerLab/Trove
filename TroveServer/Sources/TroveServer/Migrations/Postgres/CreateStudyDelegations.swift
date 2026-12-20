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


struct CreateStudyDelegations: AsyncMigration {
    private static let update = """
        NEW.id = OLD.id AND NEW.study_id = OLD.study_id AND NEW.group_id = OLD.group_id
        AND NEW.grantor_membership_id = OLD.grantor_membership_id
        AND NEW.grantor_issuer = OLD.grantor_issuer AND NEW.grantor_subject = OLD.grantor_subject
        AND NEW.client_id = OLD.client_id AND NEW.preset = OLD.preset AND NEW.created_at = OLD.created_at AND NEW.expires_at = OLD.expires_at
        AND OLD.revoked_at IS NULL AND NEW.revoked_at IS NOT NULL
        """

    private static func protectInsertion(on transaction: any Database, sql: any SQLDatabase) async throws {
        let namespace: SQLQueryString = transaction is any PostgresDatabase ? "public." : ""
        let invalid: SQLQueryString = """
            EXISTS (SELECT 1 FROM \(namespace)audit_events WHERE action = 'delegation.revoked'
                AND lower(CAST(target_id AS TEXT)) = lower(CAST(NEW.id AS TEXT)))
            OR NOT EXISTS (SELECT 1 FROM \(namespace)team_memberships m WHERE m.id = NEW.grantor_membership_id AND m.group_id = NEW.group_id
                AND m.member_issuer = NEW.grantor_issuer AND m.member_subject = NEW.grantor_subject
                AND m.created_at <= NEW.created_at AND (m.removed_at IS NULL OR NEW.created_at < m.removed_at))
            """
        if transaction is any PostgresDatabase {
            try await sql.raw("""
                CREATE FUNCTION public.trove_guard_study_delegation_insert() RETURNS trigger
                LANGUAGE plpgsql SET search_path = pg_catalog AS $$
                BEGIN
                    IF \(invalid) THEN RAISE EXCEPTION 'Delegation identity is unavailable' USING ERRCODE = '23514'; END IF;
                    RETURN NEW;
                END;
                $$
                """)
                .run()
            try await sql.raw("REVOKE ALL ON FUNCTION public.trove_guard_study_delegation_insert() FROM PUBLIC").run()
            try await sql.raw("""
                CREATE TRIGGER study_delegation_insert_guard BEFORE INSERT ON public.study_delegations FOR EACH ROW
                EXECUTE FUNCTION public.trove_guard_study_delegation_insert()
                """)
                .run()
            try await sql.raw("ALTER TABLE public.study_delegations ENABLE ALWAYS TRIGGER study_delegation_insert_guard").run()
        } else {
            try await sql.raw("""
                CREATE TRIGGER study_delegation_insert_guard BEFORE INSERT ON study_delegations FOR EACH ROW WHEN
                    (\(invalid)) OR EXISTS (SELECT 1 FROM study_delegations WHERE id = NEW.id)
                BEGIN SELECT RAISE(ABORT, 'Delegation identity is unavailable'); END
                """)
                .run()
        }
    }

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            try await transaction.schema("study_delegations")
                .id()
                .field("study_id", .uuid, .required)
                .field("group_id", .uuid, .required)
                .field("grantor_membership_id", .uuid, .required)
                .field("grantor_issuer", .string, .required)
                .field("grantor_subject", .string, .required)
                .field("client_id", .string, .required)
                .field("preset", .string, .required)
                .field("created_at", .datetime, .required)
                .field("expires_at", .datetime, .required)
                .field("revoked_at", .datetime)
                .foreignKey(["study_id", "group_id"], references: "studies", ["id", "group_id"], onDelete: .cascade)
                .foreignKey(["grantor_membership_id", "group_id"], references: "team_memberships", ["id", "group_id"], onDelete: .cascade)
                .constraint(.custom(SQLConstraint(algorithm: SQLTableConstraintAlgorithm.check(SQLRaw("""
                    preset IN ('inspectStudy', 'editStudyDraft') AND expires_at > created_at
                    AND (revoked_at IS NULL OR revoked_at >= created_at)
                    AND length(client_id) BETWEEN 1 AND 255
                    AND length(grantor_subject) BETWEEN 1 AND 255
                    AND length(grantor_issuer) BETWEEN 1 AND 2048
                    """)), name: SQLIdentifier("study_delegations_valid"))))
                .create()
            try await sql.raw("CREATE INDEX study_delegations_study ON study_delegations (study_id, created_at, id)").run()
            try await RowUpdateGuard.create(
                table: "study_delegations", admits: Self.update, message: "Delegations change only by revocation", on: transaction
            )
            if transaction is any PostgresDatabase {
                try await sql.raw("""
                    ALTER TABLE public.study_delegations ENABLE ALWAYS TRIGGER study_delegations_update_guard
                    """)
                    .run()
            }
            try await Self.protectInsertion(on: transaction, sql: sql)
        }
    }

    func revert(on database: any Database) async throws {
        try await database.schema("study_delegations").delete()
        try await RowUpdateGuard.drop(table: "study_delegations", on: database)
        if database is any PostgresDatabase, let sql = database as? any SQLDatabase {
            try await sql.raw("DROP FUNCTION public.trove_guard_study_delegation_insert()").run()
        }
    }
}
