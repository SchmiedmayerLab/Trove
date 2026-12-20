//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import SQLKit


struct CreateInvitationCodes: AsyncMigration {
    private static let postgresGuards: [SQLQueryString] = [
        """
        CREATE FUNCTION public.trove_reject_invitation_code_retirement_mutation() RETURNS trigger
        LANGUAGE plpgsql SET search_path = pg_catalog AS $$
        BEGIN RAISE EXCEPTION 'Invitation code retirement is irreversible' USING ERRCODE = '23514'; END;
        $$
        """,
        "REVOKE ALL ON FUNCTION public.trove_reject_invitation_code_retirement_mutation() FROM PUBLIC",
        """
        CREATE TRIGGER invitation_code_retirements_no_mutation BEFORE UPDATE OR DELETE OR TRUNCATE
        ON public.invitation_code_retirements FOR EACH STATEMENT
        EXECUTE FUNCTION public.trove_reject_invitation_code_retirement_mutation()
        """,
        "ALTER TABLE public.invitation_code_retirements ENABLE ALWAYS TRIGGER invitation_code_retirements_no_mutation",
        """
        CREATE FUNCTION public.trove_guard_invitation_code_identity() RETURNS trigger
        LANGUAGE plpgsql SET search_path = pg_catalog AS $$
        BEGIN
            IF TG_OP = 'DELETE' THEN
                IF EXISTS (SELECT FROM public.studies WHERE id = OLD.study_id) THEN
                    RAISE EXCEPTION 'Invitation codes are retired in their study' USING ERRCODE = '23514';
                END IF;
                RETURN OLD;
            ELSIF TG_OP = 'INSERT' THEN
                IF NEW.code LIKE 'retired:%' OR EXISTS (SELECT FROM public.invitation_code_retirements
                    WHERE id = NEW.id OR credential_verifier = NEW.credential_verifier) THEN
                    RAISE EXCEPTION 'Invitation code incarnation is retired' USING ERRCODE = '23514';
                END IF;
            ELSIF (NEW.id, NEW.study_id, NEW.credential_verifier, NEW.created_at, NEW.expires_at)
                IS DISTINCT FROM (OLD.id, OLD.study_id, OLD.credential_verifier, OLD.created_at, OLD.expires_at) THEN
                RAISE EXCEPTION 'Invitation code identity is immutable' USING ERRCODE = '23514';
            ELSIF NEW.code IS DISTINCT FROM OLD.code AND NOT (
                NEW.code = 'retired:' || lower(OLD.id::text) AND OLD.code <> NEW.code
                AND EXISTS (SELECT FROM public.invitation_code_retirements r
                    WHERE r.id = OLD.id AND r.study_id = OLD.study_id AND r.credential_verifier = OLD.credential_verifier
                    AND NOT EXISTS (SELECT FROM public.enrollments e WHERE e.invitation_code_id = OLD.id AND
                        (e.id IS DISTINCT FROM r.enrollment_id OR e.study_id IS DISTINCT FROM r.study_id
                            OR e.participant_id IS DISTINCT FROM r.participant_id)))) THEN
                RAISE EXCEPTION 'Invitation code credential is immutable until retirement' USING ERRCODE = '23514';
            END IF;
            RETURN NEW;
        END;
        $$
        """,
        "REVOKE ALL ON FUNCTION public.trove_guard_invitation_code_identity() FROM PUBLIC",
        """
        CREATE TRIGGER invitation_code_identity BEFORE INSERT OR UPDATE OR DELETE ON public.invitation_codes
        FOR EACH ROW EXECUTE FUNCTION public.trove_guard_invitation_code_identity()
        """,
        "ALTER TABLE public.invitation_codes ENABLE ALWAYS TRIGGER invitation_code_identity"
    ]

    private static let sqliteGuards: [SQLQueryString] = [
        """
        CREATE TRIGGER invitation_code_retirements_no_update BEFORE UPDATE ON invitation_code_retirements
        BEGIN SELECT RAISE(ABORT, 'Invitation code retirement is irreversible'); END
        """,
        """
        CREATE TRIGGER invitation_code_retirements_no_delete BEFORE DELETE ON invitation_code_retirements
        BEGIN SELECT RAISE(ABORT, 'Invitation code retirement is irreversible'); END
        """,
        """
        CREATE TRIGGER invitation_code_retirements_no_replacement BEFORE INSERT ON invitation_code_retirements
        WHEN EXISTS (SELECT 1 FROM invitation_code_retirements WHERE id = NEW.id)
        BEGIN SELECT RAISE(ABORT, 'Invitation code retirement is irreversible'); END
        """,
        """
        CREATE TRIGGER invitation_code_identity_insert BEFORE INSERT ON invitation_codes
        WHEN NEW.code LIKE 'retired:%' OR EXISTS (SELECT 1 FROM invitation_code_retirements
                WHERE id = NEW.id OR credential_verifier = NEW.credential_verifier)
            OR EXISTS (SELECT 1 FROM invitation_codes WHERE id = NEW.id OR code = NEW.code OR credential_verifier = NEW.credential_verifier)
        BEGIN SELECT RAISE(ABORT, 'Invitation code incarnation is retired'); END
        """,
        """
        CREATE TRIGGER invitation_code_identity_update BEFORE UPDATE ON invitation_codes
        WHEN NEW.id IS NOT OLD.id OR NEW.study_id IS NOT OLD.study_id OR NEW.credential_verifier IS NOT OLD.credential_verifier
            OR NEW.created_at IS NOT OLD.created_at OR NEW.expires_at IS NOT OLD.expires_at
            OR (NEW.code IS NOT OLD.code AND NOT (
                NEW.code = 'retired:' || lower(CAST(OLD.id AS TEXT)) AND OLD.code <> NEW.code
                AND EXISTS (SELECT 1 FROM invitation_code_retirements r
                    WHERE r.id = OLD.id AND r.study_id = OLD.study_id AND r.credential_verifier = OLD.credential_verifier
                    AND NOT EXISTS (SELECT 1 FROM enrollments e WHERE e.invitation_code_id = OLD.id AND
                        (e.id IS NOT r.enrollment_id OR e.study_id IS NOT r.study_id OR e.participant_id IS NOT r.participant_id)))))
        BEGIN SELECT RAISE(ABORT, 'Invitation code identity is immutable'); END
        """,
        """
        CREATE TRIGGER invitation_code_identity_delete BEFORE DELETE ON invitation_codes
        WHEN EXISTS (SELECT 1 FROM studies WHERE id = OLD.study_id)
        BEGIN SELECT RAISE(ABORT, 'Invitation codes are retired in their study'); END
        """
    ]

    private static func createRetirements(on transaction: any Database, sql: any SQLDatabase) async throws {
        // Missing post-checkpoint codes must still have an immutable tombstone. Do not reference the code row.
        try await transaction.schema("invitation_code_retirements")
            .id()
            .field("study_id", .uuid, .required)
            .field("enrollment_id", .uuid)
            .field("participant_id", .uuid, .sql(unsafeRaw: "CHECK ((participant_id IS NULL) = (enrollment_id IS NULL))"))
            .field("redemption_principal_id", .uuid, .sql(unsafeRaw: "CHECK (redemption_principal_id IS NULL OR enrollment_id IS NOT NULL)"))
            .field("credential_verifier", .string, .sql(unsafeRaw: "CHECK (credential_verifier IS NULL OR length(credential_verifier) = 64)"))
            .field("request", .data, .required)
            .field("effect", .data, .required)
            .unique(on: "enrollment_id", name: "invitation_retirement_enrollment")
            .unique(on: "study_id", "participant_id", name: "invitation_retirement_participant")
            .unique(on: "study_id", "redemption_principal_id", name: "invitation_retirement_principal")
            .unique(on: "credential_verifier", name: "invitation_retirement_verifier")
            .create()
        try await sql.create(index: "idx_invitation_code_retirements_study")
            .on("invitation_code_retirements")
            .column("study_id")
            .run()
    }

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw RecoveryGateError.unsupportedDatabase }
            try await transaction.schema("invitation_codes")
                .id()
                .field("study_id", .uuid, .required, .references("studies", "id", onDelete: .cascade))
                .field("code", .string, .required)
                .field("credential_verifier", .string, .required, .sql(unsafeRaw: "CHECK (length(credential_verifier) = 64)"))
                .field("expires_at", .datetime)
                .timestamps()
                .unique(on: "code")
                .unique(on: "credential_verifier")
                .create()

            try await sql.create(index: "idx_invitation_codes_study_id")
                .on("invitation_codes")
                .column("study_id")
                .run()
            try await Self.createRetirements(on: transaction, sql: sql)
            let guards = sql.dialect.name == "postgresql" ? Self.postgresGuards : Self.sqliteGuards
            for statement in guards {
                try await sql.raw(statement).run()
            }
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw RecoveryGateError.unsupportedDatabase }
            if sql.dialect.name == "postgresql" {
                try await sql.raw("LOCK TABLE public.invitation_code_retirements IN ACCESS EXCLUSIVE MODE").run()
            }
            guard try await sql.raw("SELECT id FROM invitation_code_retirements LIMIT 1").all().isEmpty else {
                throw ServerError.conflict("Invitation code history requires explicit retirement")
            }
            try await transaction.schema("invitation_codes").delete()
            try await transaction.schema("invitation_code_retirements").delete()
            if sql.dialect.name == "postgresql" {
                try await sql.raw("DROP FUNCTION public.trove_reject_invitation_code_retirement_mutation()").run()
                try await sql.raw("DROP FUNCTION public.trove_guard_invitation_code_identity()").run()
            }
        }
    }
}
