//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import SQLKit


/// Study access granted to a membership of the study's team.
/// The server never deletes a grant; deleting a draft study or its team deletes its grants. A revocation sets its time and actor
/// once; a trigger refuses any other change.
struct CreateStudyGrants: AsyncMigration {
    /// Only an active grant changes, and only by its revocation.
    private static let update = """
        NEW.id = OLD.id AND NEW.study_id = OLD.study_id AND NEW.group_id = OLD.group_id
        AND NEW.membership_id = OLD.membership_id AND NEW.kind = OLD.kind AND NEW.granted_at = OLD.granted_at
        AND NEW.granted_by_issuer = OLD.granted_by_issuer AND NEW.granted_by_subject = OLD.granted_by_subject
        AND OLD.revoked_at IS NULL
        """

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            try await transaction.schema("study_grants")
                .id()
                .field("study_id", .uuid, .required)
                .field("group_id", .uuid, .required)
                .field("membership_id", .uuid, .required)
                .field("kind", .string, .required)
                .field("granted_at", .datetime, .required)
                .field("granted_by_issuer", .string, .required)
                .field("granted_by_subject", .string, .required)
                .field("revoked_at", .datetime)
                .field("revoked_by_issuer", .string)
                .field("revoked_by_subject", .string)
                // The study and the membership belong to the same team. Deleting a draft study or the team deletes the grants.
                .foreignKey(["study_id", "group_id"], references: "studies", ["id", "group_id"], onDelete: .cascade)
                .foreignKey(["membership_id", "group_id"], references: "team_memberships", ["id", "group_id"], onDelete: .cascade)
                .constraint(.custom(SQLConstraint(algorithm: SQLTableConstraintAlgorithm.check(SQLRaw("""
                    kind IN ('data-reader', 'data-exporter', 'audit-reader', 'study-editor', 'principal-investigator')
                    AND length(granted_by_issuer) BETWEEN 1 AND 2048 AND length(granted_by_subject) BETWEEN 1 AND 255
                    AND ((revoked_at IS NULL AND revoked_by_issuer IS NULL AND revoked_by_subject IS NULL)
                        OR (revoked_at >= granted_at AND revoked_by_issuer IS NOT NULL AND revoked_by_subject IS NOT NULL
                            AND length(revoked_by_issuer) BETWEEN 1 AND 2048 AND length(revoked_by_subject) BETWEEN 1 AND 255))
                    """)), name: SQLIdentifier("study_grants_valid"))))
                .create()
            try await self.createIndexes(on: sql)
            let message = "Study grants change only by revocation"
            try await RowUpdateGuard.create(table: "study_grants", admits: Self.update, message: message, on: transaction)
        }
    }

    private func createIndexes(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE UNIQUE INDEX study_grants_active ON study_grants (study_id, membership_id, kind) WHERE revoked_at IS NULL
            """)
            .run()
        // A study has at most one principal investigator at a time. An index cannot read the membership, so a writer that
        // removes a membership revokes its grants in the same transaction; a grant of a removed membership then never
        // holds this place.
        try await sql.raw("""
            CREATE UNIQUE INDEX study_grants_principal_investigator ON study_grants (study_id)
            WHERE kind = 'principal-investigator' AND revoked_at IS NULL
            """)
            .run()
        try await sql.raw("CREATE INDEX study_grants_membership ON study_grants (membership_id) WHERE revoked_at IS NULL").run()
        try await sql.raw("CREATE INDEX study_grants_study ON study_grants (study_id, granted_at, id)").run()
    }

    func revert(on database: any Database) async throws {
        try await database.schema("study_grants").delete()
        try await RowUpdateGuard.drop(table: "study_grants", on: database)
    }
}
