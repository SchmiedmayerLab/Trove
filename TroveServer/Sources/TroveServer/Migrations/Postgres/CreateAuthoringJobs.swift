// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import SQLKit


struct CreateAuthoringJobs: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            try await self.createTable(on: transaction)
            try await self.protectSource(on: transaction)
        }
    }

    private func createTable(on database: any Database) async throws {
        try await database.schema("authoring_jobs")
            .id()
            .field("study_id", .uuid, .required, .references("studies", "id", onDelete: .cascade))
            .field("owner_key", .string, .required)
            // The delegation the job runs under; nil for interactive work. Revoking it ends the job.
            .field("delegation_id", .uuid)
            .field("request_id", .uuid, .required)
            .field("base_revision", .uuid, .required)
            .field("format", .string, .required)
            .field("source_digest", .string, .required)
            .field("source_bytes", .data)
            .field("work_until", .datetime, .required)
            .field("status", .string, .required)
            .field("passages", .data)
            .field("candidate", .data)
            .field("applied_revision", .uuid)
            .field("attempt", .uuid)
            .field("lease_until", .datetime)
            .field("revoked_at", .datetime)
            .foreignKey(["study_id", "delegation_id"], references: "study_delegations", ["study_id", "id"], onDelete: .noAction)
            .constraint(.custom(SQLConstraint(algorithm: SQLTableConstraintAlgorithm.check(SQLRaw("""
                format IN ('text', 'docx', 'pdf') AND length(source_digest) = 64 AND length(owner_key) = 64
                AND (source_bytes IS NULL OR length(source_bytes) BETWEEN 1 AND 262144)
                AND ((status IN ('cancelled', 'expired', 'revoked') AND source_bytes IS NULL)
                    OR (status NOT IN ('cancelled', 'expired', 'revoked') AND source_bytes IS NOT NULL))
                AND ((status = 'revoked' AND revoked_at IS NOT NULL AND delegation_id IS NOT NULL)
                    OR (status != 'revoked' AND revoked_at IS NULL))
                AND (candidate IS NULL OR status = 'extracted')
                AND (applied_revision IS NULL OR candidate IS NOT NULL)
                AND ((status IN ('extracting', 'extracted') AND lease_until IS NOT NULL AND attempt IS NOT NULL)
                    OR (status != 'extracting' AND lease_until IS NULL AND attempt IS NULL))
                AND ((status = 'extracted' AND passages IS NOT NULL)
                    OR (status IN ('queued', 'extracting', 'unsupported', 'cancelled', 'expired', 'revoked') AND passages IS NULL))
                """)), name: SQLIdentifier("authoring_job_lifecycle"))))
            .unique(on: "study_id", "owner_key", "request_id")
            .create()
    }

    private func protectSource(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        // Cancellation, expiry and revocation may erase the bytes. No transition may substitute another document or digest
        // or move the job to another delegation.
        if database is any PostgresDatabase {
            try await sql.raw("""
                CREATE FUNCTION trove_guard_authoring_source() RETURNS trigger AS $$
                BEGIN
                    IF NEW.source_digest IS DISTINCT FROM OLD.source_digest OR NEW.format IS DISTINCT FROM OLD.format
                        OR NEW.delegation_id IS DISTINCT FROM OLD.delegation_id
                        OR (NEW.source_bytes IS NOT NULL AND NEW.source_bytes IS DISTINCT FROM OLD.source_bytes) THEN
                        RAISE EXCEPTION 'Authoring source is immutable' USING ERRCODE = '23514';
                    END IF;
                    RETURN NEW;
                END;
                $$ LANGUAGE plpgsql
                """)
                .run()
            try await sql.raw("""
                CREATE TRIGGER authoring_source_guard BEFORE UPDATE ON authoring_jobs
                FOR EACH ROW EXECUTE FUNCTION trove_guard_authoring_source()
                """)
                .run()
            try await sql.raw("REVOKE ALL ON FUNCTION trove_guard_authoring_source() FROM PUBLIC").run()
        } else {
            try await sql.raw("""
                CREATE TRIGGER authoring_source_guard BEFORE UPDATE ON authoring_jobs
                WHEN NEW.source_digest IS NOT OLD.source_digest OR NEW.format IS NOT OLD.format
                  OR NEW.delegation_id IS NOT OLD.delegation_id
                  OR (NEW.source_bytes IS NOT NULL AND NEW.source_bytes IS NOT OLD.source_bytes)
                BEGIN SELECT RAISE(ABORT, 'Authoring source is immutable'); END
                """)
                .run()
        }
    }

    func revert(on database: any Database) async throws {
        try await database.schema("authoring_jobs").delete()
        if database is any PostgresDatabase, let sql = database as? any SQLDatabase {
            try await sql.raw("DROP FUNCTION trove_guard_authoring_source()").run()
        }
    }
}
