//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentSQL
import SQLKit


struct CreateEnrollments: AsyncMigration {
    private static func protectPostgresInvitationCodes(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION public.trove_guard_enrollment_invitation_code() RETURNS trigger
            LANGUAGE plpgsql SET search_path = pg_catalog AS $$
            BEGIN
                IF TG_OP = 'UPDATE' THEN
                    IF (NEW.id, NEW.study_id, NEW.participant_id, NEW.invitation_code_id)
                        IS NOT DISTINCT FROM (OLD.id, OLD.study_id, OLD.participant_id, OLD.invitation_code_id) THEN
                        RETURN NEW;
                    END IF;
                    IF OLD.invitation_code_id IS NOT NULL THEN
                        IF (NEW.id, NEW.study_id, NEW.participant_id, NEW.invitation_code_id)
                            IS DISTINCT FROM (OLD.id, OLD.study_id, OLD.participant_id, OLD.invitation_code_id) THEN
                            RAISE EXCEPTION 'Enrollment invitation code identity is immutable' USING ERRCODE = '23514';
                        END IF;
                        RETURN NEW;
                    END IF;
                END IF;
                IF EXISTS (SELECT FROM public.invitation_code_retirements WHERE enrollment_id = NEW.id
                    OR (study_id = NEW.study_id AND participant_id = NEW.participant_id)) THEN
                    RAISE EXCEPTION 'Enrollment incarnation is already retired' USING ERRCODE = '23514';
                END IF;
                IF NEW.invitation_code_id IS NOT NULL THEN
                    PERFORM 1 FROM public.invitation_codes WHERE id = NEW.invitation_code_id AND study_id = NEW.study_id FOR UPDATE;
                    IF NOT FOUND OR EXISTS (SELECT FROM public.invitation_code_retirements WHERE id = NEW.invitation_code_id) THEN
                        RAISE EXCEPTION 'Invitation code is unavailable' USING ERRCODE = '23514';
                    END IF;
                END IF;
                RETURN NEW;
            END;
            $$
            """)
            .run()
        try await sql.raw("REVOKE ALL ON FUNCTION public.trove_guard_enrollment_invitation_code() FROM PUBLIC").run()
        try await sql.raw("""
            CREATE TRIGGER enrollment_invitation_code BEFORE INSERT OR UPDATE OF id, participant_id, study_id, invitation_code_id
            ON public.enrollments FOR EACH ROW EXECUTE FUNCTION public.trove_guard_enrollment_invitation_code()
            """)
            .run()
        try await sql.raw("ALTER TABLE public.enrollments ENABLE ALWAYS TRIGGER enrollment_invitation_code").run()
    }

    private static func protectSQLiteInvitationCodes(on sql: any SQLDatabase) async throws {
        let invalid: SQLQueryString = """
            EXISTS (SELECT 1 FROM invitation_code_retirements WHERE enrollment_id = NEW.id
                OR (study_id = NEW.study_id AND participant_id = NEW.participant_id))
            OR (NEW.invitation_code_id IS NOT NULL AND (
                NOT EXISTS (SELECT 1 FROM invitation_codes WHERE id = NEW.invitation_code_id AND study_id = NEW.study_id)
                OR EXISTS (SELECT 1 FROM invitation_code_retirements WHERE id = NEW.invitation_code_id)))
            """
        try await sql.raw("""
            CREATE TRIGGER enrollment_invitation_code_insert BEFORE INSERT ON enrollments FOR EACH ROW WHEN \(invalid)
            BEGIN SELECT RAISE(ABORT, 'Invitation code is unavailable'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER enrollment_invitation_code_update BEFORE UPDATE ON enrollments FOR EACH ROW WHEN
                (OLD.invitation_code_id IS NOT NULL AND (NEW.id IS NOT OLD.id OR NEW.study_id IS NOT OLD.study_id
                    OR NEW.participant_id IS NOT OLD.participant_id OR NEW.invitation_code_id IS NOT OLD.invitation_code_id))
                OR (OLD.invitation_code_id IS NULL AND (NEW.id IS NOT OLD.id OR NEW.study_id IS NOT OLD.study_id
                    OR NEW.participant_id IS NOT OLD.participant_id OR NEW.invitation_code_id IS NOT OLD.invitation_code_id) AND (\(invalid)))
            BEGIN SELECT RAISE(ABORT, 'Invitation code is unavailable'); END
            """)
            .run()
    }

    private static func protectPostgresWithdrawal(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION public.trove_reject_enrollment_reactivation() RETURNS trigger
            LANGUAGE plpgsql SET search_path = pg_catalog AS $$
            BEGIN
                IF TG_OP = 'DELETE' OR NEW.withdrawn_at IS NULL
                    OR NEW.id IS DISTINCT FROM OLD.id OR NEW.participant_id IS DISTINCT FROM OLD.participant_id
                    OR NEW.study_id IS DISTINCT FROM OLD.study_id THEN
                    RAISE EXCEPTION 'Enrollment withdrawal is irreversible' USING ERRCODE = '23514';
                END IF;
                RETURN NULL;
            END;
            $$
            """)
            .run()
        try await sql.raw("REVOKE ALL ON FUNCTION public.trove_reject_enrollment_reactivation() FROM PUBLIC").run()
        try await sql.raw("""
            CREATE TRIGGER enrollment_withdrawal_is_terminal AFTER UPDATE OR DELETE ON public.enrollments
            FOR EACH ROW WHEN (OLD.withdrawn_at IS NOT NULL)
            EXECUTE FUNCTION public.trove_reject_enrollment_reactivation()
            """)
            .run()
        try await sql.raw("ALTER TABLE public.enrollments ENABLE ALWAYS TRIGGER enrollment_withdrawal_is_terminal").run()
    }

    private static func protectSQLiteWithdrawal(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE TRIGGER enrollment_withdrawal_prevents_delete BEFORE DELETE ON enrollments
            FOR EACH ROW WHEN OLD.withdrawn_at IS NOT NULL
            BEGIN SELECT RAISE(ABORT, 'Enrollment withdrawal is irreversible'); END
            """)
            .run()
        // With recursive triggers off, REPLACE may delete a conflicting row without firing its DELETE trigger.
        let replacementConflict = """
            withdrawn_at IS NOT NULL AND (
                id = NEW.id OR (participant_id = NEW.participant_id AND study_id = NEW.study_id)
                OR invitation_code_id = NEW.invitation_code_id
            )
            """
        try await sql.raw("""
            CREATE TRIGGER enrollment_withdrawal_prevents_replacement BEFORE INSERT ON enrollments
            FOR EACH ROW WHEN EXISTS (SELECT 1 FROM enrollments WHERE \(unsafeRaw: replacementConflict))
            BEGIN SELECT RAISE(ABORT, 'Enrollment withdrawal is irreversible'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER enrollment_withdrawal_is_terminal BEFORE UPDATE ON enrollments
            FOR EACH ROW WHEN (OLD.withdrawn_at IS NOT NULL AND (
                NEW.withdrawn_at IS NULL OR NEW.id IS NOT OLD.id OR NEW.participant_id IS NOT OLD.participant_id
                OR NEW.study_id IS NOT OLD.study_id
            )) OR EXISTS (SELECT 1 FROM enrollments WHERE id <> OLD.id AND \(unsafeRaw: replacementConflict))
            BEGIN SELECT RAISE(ABORT, 'Enrollment withdrawal is irreversible'); END
            """)
            .run()
    }

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw ArtifactStore.Failure.unsupportedDatabase }
            let schema = transaction.schema("enrollments")
                .id()
                .field("participant_id", .uuid, .required, .references("participants", "id", onDelete: .restrict))
                .field("study_id", .uuid, .required, .references("studies", "id", onDelete: .restrict))
                .field("invitation_code_id", .uuid, .references("invitation_codes", "id", onDelete: .restrict))
                .field("current_revision", .int, .required, .sql(unsafeRaw: "CHECK (current_revision > 0)"))
                .field("state_version", .int64, .required, .sql(.default(SQLLiteral.numeric("1"))), .sql(unsafeRaw: "CHECK (state_version > 0)"))
                .field("ends_at", .datetime)
                .field("withdrawn_at", .datetime)
                .field("participation_data", .json, .required)
                .timestamps()
                .unique(on: "participant_id", "study_id")
                .unique(on: "invitation_code_id")
                .unique(on: "id", "study_id", name: "enrollment_study_identity")
                .unique(on: "id", "study_id", "participant_id", name: "enrollment_study_participant_identity")

            try await schema.createWithoutSQLiteRowID(on: sql)
            try await sql.create(index: "idx_enrollments_study_id")
                .on("enrollments")
                .column("study_id")
                .run()
            if sql.dialect.name == "postgresql" {
                try await Self.protectPostgresWithdrawal(on: sql)
                try await Self.protectPostgresInvitationCodes(on: sql)
            } else {
                try await Self.protectSQLiteWithdrawal(on: sql)
                try await Self.protectSQLiteInvitationCodes(on: sql)
            }
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw ArtifactStore.Failure.unsupportedDatabase }
            try await transaction.schema("enrollments").delete()
            if sql.dialect.name == "postgresql" {
                try await sql.raw("DROP FUNCTION public.trove_reject_enrollment_reactivation()").run()
                try await sql.raw("DROP FUNCTION public.trove_guard_enrollment_invitation_code()").run()
            }
        }
    }
}
