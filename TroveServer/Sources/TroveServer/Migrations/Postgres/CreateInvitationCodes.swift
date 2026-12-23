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
        CREATE FUNCTION public.trove_guard_invitation_code() RETURNS trigger
        LANGUAGE plpgsql SET search_path = pg_catalog AS $$
        BEGIN
            IF TG_OP = 'DELETE' THEN
                IF EXISTS (SELECT FROM public.studies WHERE id = OLD.study_id) THEN
                    RAISE EXCEPTION 'Invitation codes are retired in their study' USING ERRCODE = '23514';
                END IF;
                RETURN OLD;
            END IF;
            IF (NEW.id, NEW.study_id, NEW.credential_verifier, NEW.created_at, NEW.expires_at)
                IS DISTINCT FROM (OLD.id, OLD.study_id, OLD.credential_verifier, OLD.created_at, OLD.expires_at) THEN
                RAISE EXCEPTION 'Invitation code identity is immutable' USING ERRCODE = '23514';
            END IF;
            IF (NEW.code, NEW.retired_at) IS DISTINCT FROM (OLD.code, OLD.retired_at)
                AND (OLD.retired_at IS NOT NULL OR NEW.retired_at IS NULL) THEN
                RAISE EXCEPTION 'Invitation codes change only by retirement' USING ERRCODE = '23514';
            END IF;
            RETURN NEW;
        END;
        $$
        """,
        "REVOKE ALL ON FUNCTION public.trove_guard_invitation_code() FROM PUBLIC",
        """
        CREATE TRIGGER invitation_code_guard BEFORE UPDATE OR DELETE ON public.invitation_codes
        FOR EACH ROW EXECUTE FUNCTION public.trove_guard_invitation_code()
        """,
        "ALTER TABLE public.invitation_codes ENABLE ALWAYS TRIGGER invitation_code_guard"
    ]

    private static let sqliteGuards: [SQLQueryString] = [
        """
        CREATE TRIGGER invitation_code_guard BEFORE UPDATE ON invitation_codes
        WHEN NEW.id IS NOT OLD.id OR NEW.study_id IS NOT OLD.study_id OR NEW.credential_verifier IS NOT OLD.credential_verifier
            OR NEW.created_at IS NOT OLD.created_at OR NEW.expires_at IS NOT OLD.expires_at
            OR ((NEW.code IS NOT OLD.code OR NEW.retired_at IS NOT OLD.retired_at)
                AND (OLD.retired_at IS NOT NULL OR NEW.retired_at IS NULL))
        BEGIN SELECT RAISE(ABORT, 'Invitation codes change only by retirement'); END
        """,
        """
        CREATE TRIGGER invitation_code_no_delete BEFORE DELETE ON invitation_codes
        WHEN EXISTS (SELECT 1 FROM studies WHERE id = OLD.study_id)
        BEGIN SELECT RAISE(ABORT, 'Invitation codes are retired in their study'); END
        """,
        // SQLite can replace a row without running its delete trigger.
        """
        CREATE TRIGGER invitation_code_no_replacement BEFORE INSERT ON invitation_codes
        WHEN EXISTS (SELECT 1 FROM invitation_codes WHERE id = NEW.id OR code = NEW.code OR credential_verifier = NEW.credential_verifier)
        BEGIN SELECT RAISE(ABORT, 'Invitation code is unavailable'); END
        """
    ]

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            try await transaction.schema("invitation_codes")
                .id()
                .field("study_id", .uuid, .required, .references("studies", "id", onDelete: .cascade))
                .field("code", .string)
                .field("credential_verifier", .string, .required, .sql(unsafeRaw: "CHECK (length(credential_verifier) = 64)"))
                .field("expires_at", .datetime)
                .field("retired_at", .datetime, .sql(unsafeRaw: "CHECK ((retired_at IS NULL) = (code IS NOT NULL))"))
                .timestamps()
                .unique(on: "code")
                .unique(on: "credential_verifier")
                .create()

            try await sql.create(index: "idx_invitation_codes_study_id")
                .on("invitation_codes")
                .column("study_id")
                .run()
            for statement in sql.dialect.name == "postgresql" ? Self.postgresGuards : Self.sqliteGuards {
                try await sql.raw(statement).run()
            }
        }
    }

    func revert(on database: any Database) async throws {
        try await database.schema("invitation_codes").delete()
        if let sql = database as? any SQLDatabase, sql.dialect.name == "postgresql" {
            try await sql.raw("DROP FUNCTION public.trove_guard_invitation_code()").run()
        }
    }
}
